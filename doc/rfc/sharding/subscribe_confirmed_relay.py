"""
A simplified model of the relay with IPROTO_SUBSCRIBE_TYPE_CONFIRMED, see
subscribe_confirmed.md, section "Relay operation".

WAL is a list of rows, and the relay returns the rows it would send to the
subscriber. A DML row stands for a whole transaction: its LSN is the LSN of the
last global row, and is_sync is the WAIT_ACK flag of the last row. The model
shows how the cursors work, how pending PROMOTEs are applied and how the
relay restarts: it has no xlog files, no waiting for new rows, no NOPs in
place of the skipped rows, and no clearing of the WAIT_SYNC and WAIT_ACK
flags. Positions in WAL stand for vclocks: the LSNs of each replica_id grow
with the position, so the vclock of the rows before a position covers
exactly them.

Segments. The applied ownership changes split WAL into segments, each with a
single owner of the limbo queue (or none after a DEMOTE). A segment ends with
the row applying the change: an instant PROMOTE or DEMOTE, or the CONFIRM of a
pending PROMOTE. Inside a segment:

- all the sync rows belong to the owner, and so does every row written while
  the queue is not empty: its async rows are queued behind the sync ones,
  foreign transactions are refused;
- the queue is resolved by the CONFIRMs of the owner, each confirms a prefix
  of it, and by its ROLLBACKs, each rolls back a suffix of it;
- the end of the segment resolves the whole queue: the sync rows up to the
  border are confirmed with the async rows queued behind them, the rest are
  rolled back from the first sync row above the border still in the queue.

So everything a row of the owner can wait for lies in its own segment.

The model expects WAL the limbo accepted, as described above. Besides:

- a transaction CONFIRM or a ROLLBACK is written by the owner;
- a pending PROMOTE is confirmed only by its author, and only if it is not
  poisoned (see drop_poisoned()): a CONFIRM of a poisoned one is refused and
  not written;
- a CONFIRM of a covered PROMOTE (one a chain carried in its confirmed
  vclock) is accepted as a no-op;
- the LSNs of each replica_id grow with the WAL position.

check() validates the examples against these rules, see limbo_replay(), and
restarts the relay at every position, see check_restarts(). test_random()
does the same for random WALs: a WAL is valid if limbo_replay() accepts it.

Run it with `python3 subscribe_confirmed_relay.py`: it checks the examples at
the end with assertions.
"""

import random
from dataclasses import dataclass, field


@dataclass(kw_only=True)
class Row:
    replica_id: int  # replica_id of the author (row header)
    lsn: int  # LSN of the row itself (row header)


@dataclass(kw_only=True)
class DML(Row):
    is_sync: bool = False


@dataclass(kw_only=True)
class Confirm(Row):
    confirm_lsn: int  # confirms the rows of its author up to it (body)


@dataclass(kw_only=True)
class Rollback(Row):
    rollback_lsn: int  # rolls back the rows of its author from it (body)


@dataclass(kw_only=True)
class OwnerChange(Row):
    """A PROMOTE or DEMOTE."""

    term: int
    # The confirmed vclock to apply.
    vclock: dict = field(default_factory=dict)
    # The verdict on the queue of the owner its author saw: its rows up to
    # confirm_lsn are confirmed, the newer ones are rolled back.
    # vclock[prev_owner] can be above confirm_lsn, when the previous owner is
    # the author or the author of a chained PROMOTE: it names the PROMOTE
    # row.
    prev_owner: int = 0
    confirm_lsn: int = 0


@dataclass(kw_only=True)
class Promote(OwnerChange):
    # Pending until the CONFIRM of its own LSN by its author.
    wait_ack: bool = False


@dataclass(kw_only=True)
class Demote(OwnerChange):
    pass


def border(owner, row):
    """
    The border of the queue of the segment owner set by the applied PROMOTE
    or DEMOTE row, as in txn_limbo_apply_promote(). It is confirm_lsn when
    the row was built against this owner, even if it is the author.
    Otherwise an older PROMOTE, chained by this one, was applied behind its
    back and made its author the owner: the row confirms none of its
    transactions, txn_limbo_filter_promote_pre_commit() checked that.
    """
    return row.confirm_lsn if owner == row.prev_owner else 0


@dataclass
class RollbackInterval:
    """
    The rows of O from the first sync row with LSN >= L still in the queue up
    to the resolving row are rolled back, as txn_limbo_queue_apply_rollback()
    starts from the first sync entry. The confirmed rows have left the queue,
    even with LSN >= L, see test_border_below_confirmed(). The async rows of O
    before it are not in the interval: for an applied PROMOTE they are queued
    behind the confirmed sync rows, and txn_limbo_queue_apply_confirm() commits
    them. No other DML rows lie between the first rolled back row and the
    resolving row: while the queue is not empty, foreign transactions are
    refused. The LSNs of O grow with the WAL position, so its rows below L are
    before the interval.
    """

    replica_id: int  # O, the owner of the rolled back transactions
    lsn: int  # L
    end: int  # position of the resolving row in WAL


@dataclass
class Hold:
    """
    A row from its position to the row resolving it: a rolled back sync row
    to its rollback, a pending PROMOTE to the row that applied, replaced or
    dropped it. See Relay.subscriber_spos().
    """

    pos: int  # position of the row
    end: int = None  # position of the resolving row, None while unknown


class Relay:
    def __init__(self, wal, start=0, received=0):
        """
        Start reading WAL from the position start with an empty state. The
        rows before received are covered by the vclock of the subscriber:
        xpos handles them as usual, but does not send them.
        """
        assert start <= received
        self.wal = wal
        self.received = received
        self.xpos = start  # cursor sending rows
        self.xahead = start  # cursor reading resolutions ahead of xpos
        self.confirmed = {}  # vclock of confirmed LSNs
        # Owner of the segment under xahead. 0 after a DEMOTE, or while
        # unknown, until the first sync row or applied ownership change.
        self.owner = 0
        self.term = 0  # the greatest applied term
        # replica_id -> (its latest pending PROMOTE, its Hold)
        self.pending = {}
        # Holds of the pending PROMOTEs and of the rolled back sync rows.
        self.holds = []
        # Rolled back intervals, ordered by the resolving row. All of them are
        # in the segment of xpos: xahead passes xpos only while the row under
        # xpos is unresolved, and the end of its segment resolves it at the
        # latest. Then xpos reaches xahead without blocking again: the rest of
        # the queue is resolved too. So all the intervals have the same owner.
        #
        # Without ROLLBACK rows a list would not be needed: only an applied
        # PROMOTE rolls back, and it ends the segment of xpos. See the
        # ROLLBACK branch in ahead_step().
        self.rollbacks = []
        # xpos skips the rows before it: it has met a rolled back sync row,
        # and the rows after it up to its rollback are rolled back too.
        self.skip_end = 0

    def ahead_step(self):
        """Process one row under xahead: only its header and resolutions."""
        row = self.wal[self.xahead]
        if isinstance(row, DML) and row.is_sync and self.owner == 0:
            self.owner = row.replica_id
        if isinstance(row, Confirm):
            p = self.pending.get(row.replica_id)
            if p is not None and p[0].lsn == row.confirm_lsn:
                # Confirm PROMOTE.
                self.end_pending(row.replica_id)
                self.apply_promote(p[0])
            else:
                self.confirm(row.replica_id, row.confirm_lsn)
                self.drop_poisoned()
        elif isinstance(row, Rollback):
            # ROLLBACK rows are written only by the rollback on a quorum
            # timeout (txn_limbo_wait_complete()), which is to be removed.
            # It rolls back from the first entry with a waiting fiber, so
            # older entries without one (not waiting for the commit, or
            # detached) stay unresolved. While xpos is blocked on such an
            # entry, xahead can pass several disjoint ROLLBACKs of the rows
            # after it, which need remembering. See test_timeout_rollbacks().
            self.add_rollback(
                RollbackInterval(row.replica_id, row.rollback_lsn, self.xahead)
            )
        elif isinstance(row, Promote) and row.wait_ack:
            # Replaces the previous pending PROMOTE of the same replica_id.
            if row.replica_id in self.pending:
                self.end_pending(row.replica_id)
            hold = Hold(self.xahead)
            self.holds.append(hold)
            self.pending[row.replica_id] = (row, hold)
        elif isinstance(row, OwnerChange):
            self.apply_promote(row)
        self.xahead += 1

    def apply_promote(self, row):
        """
        Apply the PROMOTE or DEMOTE row: end the segment under xahead. Its
        queue is confirmed up to the border and rolled back after it. The
        resolving row is the one under xahead: the CONFIRM or the
        PROMOTE/DEMOTE itself. Then its confirmed vclock is applied, as the
        limbo does. It can name the rows above the border, see
        OwnerChange.prev_owner: the interval is already known, and rule 1
        goes first.
        """
        if self.owner != 0:
            b = border(self.owner, row)
            self.confirm(self.owner, b)
            self.add_rollback(RollbackInterval(self.owner, b + 1, self.xahead))
        for replica_id, lsn in row.vclock.items():
            self.confirm(replica_id, lsn)
        self.owner = 0 if isinstance(row, Demote) else row.replica_id
        self.term = max(self.term, row.term)
        self.drop_poisoned()

    def end_pending(self, replica_id):
        _, hold = self.pending.pop(replica_id)
        hold.end = self.xahead

    def drop_poisoned(self):
        """
        Drop the pending PROMOTEs which can never be confirmed, as
        txn_limbo_promote_entry_why_poisoned() would refuse their CONFIRMs:
        - the term is not above the greatest applied term. This includes the
          covered PROMOTEs: an applied chain has them in its confirmed vclock,
          their late CONFIRMs confirm nothing new;
        - its confirmed vclock is behind the confirmed vclock of the relay: for
          example, the previous owner confirmed its transactions beyond the
          PROMOTE.
        The term map condition of the limbo is not modeled: a PROMOTE
        poisoned only by it is kept, which only holds the xlog files longer.
        The rest can still be applied, there can be several of them, see
        test_delayed_ack(). After a restart the relay does not know the
        confirmations before its start and can keep a poisoned PROMOTE. It
        is safe: the PROMOTE is never confirmed and only holds the xlog files
        until it is dropped.
        """
        for r, (p, _) in list(self.pending.items()):
            if p.term <= self.term or any(
                lsn > p.vclock.get(i, 0) for i, lsn in self.confirmed.items()
            ):
                self.end_pending(r)

    def confirm(self, replica_id, lsn):
        self.confirmed[replica_id] = max(
            self.confirmed.get(replica_id, 0), lsn
        )

    def is_confirmed(self, row):
        """
        Rule 2: confirmed unless in a known rolled back interval. A CONFIRM
        after a ROLLBACK can name an LSN above the rolled back rows.
        """
        return row.lsn <= self.confirmed.get(row.replica_id, 0)

    def add_rollback(self, new):
        """
        All the intervals have the same owner, see self.rollbacks. A new one
        does not replace the older ones even with a lower L: an older one
        ends earlier, and the rows of O after its end are not in it. For
        example, a ROLLBACK leaves an older unresolved sync row in the queue,
        async rows are queued behind it, and an applied PROMOTE confirms it:
        the async rows are committed.
        """
        assert all(i.replica_id == new.replica_id for i in self.rollbacks)
        self.rollbacks.append(new)

    def is_rolled_back(self, row):
        """
        Rule 1: return the position of the rollback of the row under xpos,
        or None. A sync row with LSN >= L is in the interval: all the intervals
        end after xpos, and the row under xpos is before the resolving rows, so
        the row is of their owner. It is not confirmed: xpos meets a confirmed
        row before the interval is known, as its CONFIRM stops xahead first,
        see test_border_below_confirmed(). The earliest ending interval
        resolves the row first. The rows after it up to the end of the interval
        are queued behind it and rolled back too: xpos skips them. An async row
        is checked only this way: the async rows of O right after the border
        have LSN >= L, but are committed, see test_async_after_border(). A
        skipped sync row is not checked again: it is rolled back by skip_end at
        the latest, and an interval ending later does not start at it, see
        test_promote_after_rollback().
        """
        if self.xpos < self.skip_end:
            return self.skip_end
        if row.is_sync:
            for i in self.rollbacks:
                assert i.replica_id == row.replica_id
                if row.lsn >= i.lsn:
                    self.skip_end = i.end
                    return i.end
        return None

    def subscriber_spos(self, received):
        """
        The position of the GC consumer when the subscriber has received the
        rows before received. A restart reads from there with an empty state,
        see check_restarts(). The consumer does not pass a hold pending at
        it, that is, written before it and resolved at it or after:
        - a rolled back sync row: the rows after it can be queued behind it
          and rolled back together with it, and xpos must see it to wait for
          the rollback. A confirmed sync row does not matter: the async rows
          queued behind it are committed with it, and rule 4 sends them;
        - a PROMOTE: a restart must see it to apply it.
        Moving the consumer back to a hold can reveal an older one pending
        there.
        """
        s = received
        while True:
            older = [
                h.pos
                for h in self.holds
                if h.pos < s and (h.end is None or h.end >= s)
            ]
            if not older:
                return s
            s = min(older)

    def run(self):
        """Return the rows sent to the subscriber."""
        sent = []
        while self.xpos < len(self.wal):
            # xahead is never behind xpos: the resolutions xpos passes are
            # already accounted for.
            while self.xahead <= self.xpos:
                self.ahead_step()
            row = self.wal[self.xpos]
            if not isinstance(row, DML):
                # Rule 5: synchro rows are sent as NOPs, not modeled here. A
                # rollback is removed when xpos passes its resolving row.
                if self.rollbacks and self.rollbacks[0].end == self.xpos:
                    self.rollbacks.pop(0)
            elif (end := self.is_rolled_back(row)) is not None:
                # Rule 1 goes first, see is_confirmed().
                if row.is_sync:
                    self.holds.append(Hold(self.xpos, end))
            elif row.is_sync and not self.is_confirmed(row):
                # Rule 3: xpos stays, xahead reads further until the
                # resolution.
                if self.xahead == len(self.wal):
                    break  # end of WAL: wait for new rows
                self.ahead_step()
                continue
            else:
                # Rules 2 and 4, the rows the subscriber has are not sent.
                if self.xpos >= self.received:
                    sent.append(row)
            self.xpos += 1
        return sent


def limbo_replay(wal):
    """
    An independent check: replay WAL on a model of the limbo queue, the way
    the node writing it did, and return the rows the relay must send: the
    committed DML rows in WAL order, up to the first unresolved one. It has
    no cursors and intervals, and keeps the pending PROMOTEs like the limbo
    does, until replaced: only border() is shared with Relay. It also checks
    that WAL follows the rules of the segments.
    """
    queue = []  # positions of the queued DML rows
    committed = {}  # position -> True if committed, False if rolled back
    owner = None  # unknown until the first sync row, 0 after DEMOTE
    term = 0  # the greatest applied term
    confirmed = {}  # confirmed vclock
    pending = {}
    term_owners = {}  # term -> replica_id: one leader per term

    def confirm(lsn):
        confirmed[owner] = max(confirmed.get(owner, 0), lsn)
        while queue and (not wal[queue[0]].is_sync or wal[queue[0]].lsn <= lsn):
            committed[queue.pop(0)] = True

    def rollback(lsn):
        while queue and wal[queue[-1]].lsn >= lsn:
            committed[queue.pop()] = False

    def apply(row):
        nonlocal owner, term
        # Not poisoned.
        assert row.term > term
        assert all(
            lsn <= row.vclock.get(r, 0) for r, lsn in confirmed.items()
        )
        if owner:
            b = border(owner, row)
            confirm(b)
            rollback(b + 1)
        assert not queue
        owner = 0 if isinstance(row, Demote) else row.replica_id
        term = row.term
        for r, lsn in row.vclock.items():
            confirmed[r] = max(confirmed.get(r, 0), lsn)

    last_lsn = {}
    for pos, row in enumerate(wal):
        assert row.lsn > last_lsn.get(row.replica_id, 0)
        last_lsn[row.replica_id] = row.lsn
        if isinstance(row, OwnerChange):
            owner_of_term = term_owners.setdefault(row.term, row.replica_id)
            assert owner_of_term == row.replica_id
        if isinstance(row, DML):
            if row.is_sync and owner is None:
                owner = row.replica_id
            if row.is_sync or queue:
                assert row.replica_id == owner
                queue.append(pos)
            else:
                committed[pos] = True
        elif isinstance(row, Confirm):
            # As txn_limbo_filter_confirm(): a CONFIRM of the already
            # confirmed, a covered PROMOTE included, is a no-op. Otherwise
            # it applies a pending PROMOTE, which must not be poisoned, or
            # confirms the transactions of the owner.
            p = pending.get(row.replica_id)
            if row.confirm_lsn <= confirmed.get(row.replica_id, 0):
                pass
            elif p is not None and p.lsn == row.confirm_lsn:
                del pending[row.replica_id]
                apply(p)
            else:
                assert row.replica_id == owner
                confirm(row.confirm_lsn)
        elif isinstance(row, Rollback):
            assert row.replica_id == owner
            rollback(row.rollback_lsn)
        elif isinstance(row, Promote) and row.wait_ack:
            pending[row.replica_id] = row
        else:
            apply(row)

    sent = []
    for pos, row in enumerate(wal):
        if not isinstance(row, DML):
            continue
        if pos not in committed:
            break
        if committed[pos]:
            sent.append(row)
    return sent


def check_restarts(wal, relay, sent):
    """
    Restart the relay after the subscriber has received the rows before each
    position xpos reached. The restart reads from the GC consumer with an
    empty state and must send the same rows as the full run. The consumer
    can be behind: the source has not got the latest acknowledgements.
    """
    pos = {id(row): i for i, row in enumerate(wal)}
    for received in range(relay.xpos + 1):
        expected = [r for r in sent if pos[id(r)] >= received]
        for acked in range(received + 1):
            restart = Relay(wal, relay.subscriber_spos(acked), received)
            assert restart.run() == expected


def ids(rows):
    return [(r.replica_id, r.lsn) for r in rows]


def check(wal, expected):
    relay = Relay(wal)
    sent = relay.run()
    assert ids(sent) == expected
    assert ids(limbo_replay(wal)) == expected
    check_restarts(wal, relay, sent)
    return relay


def test_rollback_and_pending_promote():
    """
    Owner 1 writes sync 1, 2 and async 3. CONFIRM confirms 1, ROLLBACK rolls
    back 2 and 3, which was waiting for 2 in the limbo. Then node 2 writes a
    pending PROMOTE confirming owner 1 up to 6. While it is pending, owner 1
    writes sync 7 and confirms 6, then async 9, queued behind 7. The CONFIRM
    of the PROMOTE by node 2 applies it: 7 and 9 are rolled back. Sync 2:5
    of the new owner is not confirmed yet, the relay waits for it.
    """
    check(
        [
            DML(replica_id=1, lsn=1, is_sync=True),
            DML(replica_id=1, lsn=2, is_sync=True),
            DML(replica_id=1, lsn=3),
            Confirm(replica_id=1, lsn=4, confirm_lsn=1),
            Rollback(replica_id=1, lsn=5, rollback_lsn=2),
            DML(replica_id=1, lsn=6, is_sync=True),
            Promote(
                replica_id=2,
                lsn=1,
                term=2,
                vclock={1: 6, 2: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=6,
            ),
            DML(replica_id=1, lsn=7, is_sync=True),
            Confirm(replica_id=1, lsn=8, confirm_lsn=6),
            DML(replica_id=1, lsn=9),
            Confirm(replica_id=2, lsn=2, confirm_lsn=1),
            DML(replica_id=2, lsn=3, is_sync=True),
            Confirm(replica_id=2, lsn=4, confirm_lsn=3),
            DML(replica_id=2, lsn=5, is_sync=True),
        ],
        [(1, 1), (1, 6), (2, 3)],
    )


def test_chain_legacy_promote_demote():
    """
    The PROMOTE of node 2 is never confirmed: node 3 chains its PROMOTE on
    top of it, and its CONFIRM rolls back sync 2 of owner 1. A PROMOTE
    written with elections off is applied at once and rolls back sync 3 of
    owner 3. Its confirmed vclock is filled from the local state, as
    txn_limbo_promote_entry_create() does.
    """
    check(
        [
            DML(replica_id=1, lsn=1, is_sync=True),
            Promote(
                replica_id=2,
                lsn=1,
                term=2,
                vclock={1: 1, 2: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=1,
            ),
            DML(replica_id=1, lsn=2, is_sync=True),
            Promote(
                replica_id=3,
                lsn=1,
                term=3,
                vclock={1: 1, 2: 1, 3: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=1,
            ),
            Confirm(replica_id=3, lsn=2, confirm_lsn=1),
            DML(replica_id=3, lsn=3, is_sync=True),
            Promote(
                replica_id=4,
                lsn=1,
                term=4,
                vclock={1: 1, 2: 1, 3: 1},
                prev_owner=3,
                confirm_lsn=1,
            ),
            DML(replica_id=4, lsn=2, is_sync=True),
            Demote(
                replica_id=4,
                lsn=3,
                term=5,
                vclock={1: 1, 2: 1, 3: 1, 4: 2},
                prev_owner=4,
                confirm_lsn=2,
            ),
            DML(replica_id=4, lsn=4),
        ],
        [(1, 1), (4, 2), (4, 4)],
    )


def test_covered_promote():
    """
    The PROMOTE of node 2 is covered: node 3 chains its PROMOTE on top of
    it, and its CONFIRM applies both. Later node 1 becomes the owner again
    and writes sync 4. Only then the late CONFIRM of the covered PROMOTE of
    node 2 arrives. It confirms nothing new and must not roll back sync 1:4.
    """
    check(
        [
            DML(replica_id=1, lsn=1, is_sync=True),
            Promote(
                replica_id=2,
                lsn=1,
                term=2,
                vclock={1: 1, 2: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=1,
            ),
            Promote(
                replica_id=3,
                lsn=1,
                term=3,
                vclock={1: 1, 2: 1, 3: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=1,
            ),
            Confirm(replica_id=3, lsn=2, confirm_lsn=1),
            DML(replica_id=3, lsn=3, is_sync=True),
            Confirm(replica_id=3, lsn=4, confirm_lsn=3),
            Promote(
                replica_id=1,
                lsn=2,
                term=4,
                vclock={1: 2, 2: 1, 3: 3},
                wait_ack=True,
                prev_owner=3,
                confirm_lsn=3,
            ),
            Confirm(replica_id=1, lsn=3, confirm_lsn=2),
            DML(replica_id=1, lsn=4, is_sync=True),
            Confirm(replica_id=2, lsn=2, confirm_lsn=1),
            Confirm(replica_id=1, lsn=5, confirm_lsn=4),
        ],
        [(1, 1), (3, 3), (1, 4)],
    )


def test_self_repromote():
    """
    Owner 1 confirms sync 1 and writes sync 3, which does not reach a
    quorum. Node 2 is elected without 1:3, its PROMOTE confirms owner 1 up
    to 1, but it loses leadership before confirming it. Node 1 is elected
    again and chains its PROMOTE over the pending one of node 2: the verdict
    on its own queue is inherited, so the PROMOTE of node 1 rolls back its
    own sync 1:3, although vclock[1] names the PROMOTE row 1:4.
    """
    check(
        [
            DML(replica_id=1, lsn=1, is_sync=True),
            Confirm(replica_id=1, lsn=2, confirm_lsn=1),
            DML(replica_id=1, lsn=3, is_sync=True),
            Promote(
                replica_id=2,
                lsn=1,
                term=2,
                vclock={1: 1, 2: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=1,
            ),
            Promote(
                replica_id=1,
                lsn=4,
                term=3,
                vclock={1: 4, 2: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=1,
            ),
            Confirm(replica_id=1, lsn=5, confirm_lsn=4),
            DML(replica_id=1, lsn=6, is_sync=True),
            Confirm(replica_id=1, lsn=7, confirm_lsn=6),
        ],
        [(1, 1), (1, 6)],
    )


def test_delayed_ack():
    """
    The delayed acknowledgement race. Node 2 wins term 11 and writes a
    pending PROMOTE. Node 3 acks it in term 11, the ack gets delayed. Node 3
    wins term 12 with the vote of node 1 and chains its PROMOTE over the one
    of node 2. Meanwhile owner 1 writes sync 1:7. The delayed ack lands,
    node 2 confirms its PROMOTE, rolls back 1:7, becomes the owner and writes
    sync 2:3 before it sees term 12. The CONFIRM of the PROMOTE of node 3
    rolls back 2:3: that PROMOTE was built against owner 1, so it confirms
    nothing of owner 2.

    A restart while the subscriber has not received 3:2 must read the
    PROMOTE of node 3, and the PROMOTE of node 2 pending there too: otherwise
    it takes the owner from 1:7 and applies the PROMOTE of node 3 against it.
    """
    check(
        [
            DML(replica_id=1, lsn=5, is_sync=True),
            Confirm(replica_id=1, lsn=6, confirm_lsn=5),
            Promote(
                replica_id=2,
                lsn=1,
                term=11,
                vclock={1: 5, 2: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=5,
            ),
            Promote(
                replica_id=3,
                lsn=1,
                term=12,
                vclock={1: 5, 2: 1, 3: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=5,
            ),
            DML(replica_id=1, lsn=7, is_sync=True),
            Confirm(replica_id=2, lsn=2, confirm_lsn=1),
            DML(replica_id=2, lsn=3, is_sync=True),
            Confirm(replica_id=3, lsn=2, confirm_lsn=1),
            DML(replica_id=3, lsn=3, is_sync=True),
            Confirm(replica_id=3, lsn=4, confirm_lsn=3),
        ],
        [(1, 5), (3, 3)],
    )


def test_rollback_then_promote():
    """
    A timeout ROLLBACK, then a PROMOTE. Sync 1:1 waits for nothing, so the
    quorum timeout of 1:2 rolls back only 1:2. Node 2 is elected without
    1:1, and its PROMOTE rolls back the rest of the queue of owner 1. The
    second interval starts lower than the first one: it contains 1:1.
    """
    check(
        [
            DML(replica_id=1, lsn=1, is_sync=True),
            DML(replica_id=1, lsn=2, is_sync=True),
            Rollback(replica_id=1, lsn=3, rollback_lsn=2),
            Promote(
                replica_id=2,
                lsn=1,
                term=2,
                vclock={2: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=0,
            ),
            Confirm(replica_id=2, lsn=2, confirm_lsn=1),
            DML(replica_id=2, lsn=3, is_sync=True),
            Confirm(replica_id=2, lsn=4, confirm_lsn=3),
        ],
        [(2, 3)],
    )


def test_timeout_rollbacks():
    """
    Disjoint timeout ROLLBACKs. Sync 1:1 and 1:4 wait for nothing, 1:2 and
    1:5 time out. xpos is blocked on 1:1 until the CONFIRM, and xahead passes
    both ROLLBACKs meanwhile: two intervals are kept at once. The CONFIRM
    names 1:4, above the rolled back 1:2.
    """
    check(
        [
            DML(replica_id=1, lsn=1, is_sync=True),
            DML(replica_id=1, lsn=2, is_sync=True),
            Rollback(replica_id=1, lsn=3, rollback_lsn=2),
            DML(replica_id=1, lsn=4, is_sync=True),
            DML(replica_id=1, lsn=5, is_sync=True),
            Rollback(replica_id=1, lsn=6, rollback_lsn=5),
            Confirm(replica_id=1, lsn=7, confirm_lsn=4),
        ],
        [(1, 1), (1, 4)],
    )


def test_poisoned_promote():
    """
    The PROMOTE of node 2 is never confirmed, and node 3 is elected without
    seeing it: its PROMOTE does not cover the one of node 2. Once it is
    applied, the PROMOTE of node 2 is poisoned and can never be confirmed:
    the relay forgets it.
    """
    relay = check(
        [
            DML(replica_id=1, lsn=1, is_sync=True),
            Confirm(replica_id=1, lsn=2, confirm_lsn=1),
            Promote(
                replica_id=2,
                lsn=1,
                term=2,
                vclock={1: 1, 2: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=1,
            ),
            Promote(
                replica_id=3,
                lsn=1,
                term=3,
                vclock={1: 1, 3: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=1,
            ),
            Confirm(replica_id=3, lsn=2, confirm_lsn=1),
            DML(replica_id=3, lsn=3, is_sync=True),
            Confirm(replica_id=3, lsn=4, confirm_lsn=3),
        ],
        [(1, 1), (3, 3)],
    )
    assert relay.pending == {}


def test_old_owner_poisons_promote():
    """
    Node 2 writes a pending PROMOTE confirming owner 1 up to 1, but owner 1
    confirms its sync 3 before it learns about the new term. The PROMOTE of
    node 2 is poisoned: the confirmed vclock is ahead of its one. The relay
    forgets it, so it does not hold the xlog files until the next ownership
    change.
    """
    relay = check(
        [
            DML(replica_id=1, lsn=1, is_sync=True),
            Confirm(replica_id=1, lsn=2, confirm_lsn=1),
            Promote(
                replica_id=2,
                lsn=1,
                term=2,
                vclock={1: 1, 2: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=1,
            ),
            DML(replica_id=1, lsn=3, is_sync=True),
            Confirm(replica_id=1, lsn=4, confirm_lsn=3),
            DML(replica_id=1, lsn=5, is_sync=True),
            Confirm(replica_id=1, lsn=6, confirm_lsn=5),
        ],
        [(1, 1), (1, 3), (1, 5)],
    )
    assert relay.pending == {}


def test_restart_during_promote():
    """
    The subscriber has V = {1: 6, 2: 1}: it received the pending PROMOTE
    2:1 and the rolled back 1:6 as NOPs, but not the CONFIRM 2:2 which
    applied the PROMOTE and rolled back 1:6 and 1:7. A restart from V would
    take 2:2 for a CONFIRM of transactions and would wait for 1:7 forever.
    The consumer holds the PROMOTE, at {1: 5}, and the restart reads it.
    """
    wal = [
        DML(replica_id=1, lsn=4, is_sync=True),
        Confirm(replica_id=1, lsn=5, confirm_lsn=4),
        Promote(
            replica_id=2,
            lsn=1,
            term=2,
            vclock={1: 4, 2: 1},
            wait_ack=True,
            prev_owner=1,
            confirm_lsn=4,
        ),
        DML(replica_id=1, lsn=6, is_sync=True),
        DML(replica_id=1, lsn=7, is_sync=True),
        Confirm(replica_id=2, lsn=2, confirm_lsn=1),
        DML(replica_id=2, lsn=3, is_sync=True),
        Confirm(replica_id=2, lsn=4, confirm_lsn=3),
    ]
    relay = check(wal, [(1, 4), (2, 3)])
    received = 4
    assert relay.subscriber_spos(received) == 2
    assert ids(Relay(wal, received, received).run()) == []


def test_restart_behind_rollback():
    """
    The subscriber has received sync 1:3 as a NOP, but not the ROLLBACK
    which rolled it back together with async 1:4 queued behind it. A restart
    from the vclock of the subscriber would send 1:4. The consumer holds
    1:3, and the restart waits for its resolution.
    """
    wal = [
        DML(replica_id=1, lsn=1, is_sync=True),
        Confirm(replica_id=1, lsn=2, confirm_lsn=1),
        DML(replica_id=1, lsn=3, is_sync=True),
        DML(replica_id=1, lsn=4),
        Rollback(replica_id=1, lsn=5, rollback_lsn=3),
    ]
    relay = check(wal, [(1, 1)])
    received = 3
    assert relay.subscriber_spos(received) == 2
    assert ids(Relay(wal, received, received).run()) == [(1, 4)]


def test_async_after_border():
    """
    Async 1:2 is queued behind sync 1:1. The PROMOTE of node 2 confirms owner
    1 up to 1: txn_limbo_queue_apply_confirm() commits 1:2 too, and the
    rollback starts from the first sync row above the border, here none.
    """
    check(
        [
            DML(replica_id=1, lsn=1, is_sync=True),
            DML(replica_id=1, lsn=2),
            Promote(
                replica_id=2,
                lsn=1,
                term=2,
                vclock={1: 1, 2: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=1,
            ),
            Confirm(replica_id=2, lsn=2, confirm_lsn=1),
        ],
        [(1, 1), (1, 2)],
    )


def test_promote_after_rollback():
    """
    Sync 1:1 waits for nothing, the quorum timeout of 1:2 rolls back only
    1:2. Async 1:4 is queued behind 1:1. The PROMOTE of node 2 confirms owner
    1 up to 1 and commits 1:4. Its interval starts at the same L as the one
    of the ROLLBACK, but does not contain 1:2, rolled back earlier, nor
    any other sync row.
    """
    check(
        [
            DML(replica_id=1, lsn=1, is_sync=True),
            DML(replica_id=1, lsn=2, is_sync=True),
            Rollback(replica_id=1, lsn=3, rollback_lsn=2),
            DML(replica_id=1, lsn=4),
            Promote(
                replica_id=2,
                lsn=1,
                term=2,
                vclock={1: 1, 2: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=1,
            ),
            Confirm(replica_id=2, lsn=2, confirm_lsn=1),
        ],
        [(1, 1), (1, 4)],
    )


def random_wal(rng, size):
    """
    A random WAL. It is not always valid: the caller keeps the ones
    limbo_replay() accepts.
    """
    nodes = (1, 2, 3)
    wal = []
    lsns = dict.fromkeys(nodes, 0)
    owner = 1
    queue = []  # unresolved sync LSNs of the owner
    confirmed = {}
    terms = [1]  # the terms written so far
    applied_term = 1
    pending = {}

    def write(cls, replica_id, **kwargs):
        lsns[replica_id] += 1
        row = cls(replica_id=replica_id, lsn=lsns[replica_id], **kwargs)
        wal.append(row)
        return row

    for _ in range(size):
        action = rng.random()
        if action < 0.3 and owner != 0:
            queue.append(write(DML, owner, is_sync=True).lsn)
        elif action < 0.4:
            write(DML, owner if queue else rng.choice(nodes))
        elif action < 0.55 and queue and owner not in pending:
            lsn = rng.choice(queue)
            write(Confirm, owner, confirm_lsn=lsn)
            queue = [q for q in queue if q > lsn]
            confirmed[owner] = lsn
        elif action < 0.6 and queue and owner not in pending:
            lsn = rng.choice(queue)
            write(Rollback, owner, rollback_lsn=lsn)
            queue = [q for q in queue if q < lsn]
        elif action < 0.75:
            # A PROMOTE built on the local state or chained over a pending
            # one, with a new term.
            author = rng.choice(nodes)
            terms.append(max(terms) + 1)
            base = rng.choice([None] + list(pending.values()))
            vclock = dict(confirmed)
            if base is not None and base.replica_id != author:
                vclock.update(base.vclock)
                prev_owner, confirm_lsn = base.prev_owner, base.confirm_lsn
            else:
                prev_owner = owner
                confirm_lsn = rng.choice([confirmed.get(owner, 0)] + queue)
                vclock[owner] = confirm_lsn
            vclock[author] = lsns[author] + 1
            cls = Demote if rng.random() < 0.1 else Promote
            wait_ack = cls is Promote and rng.random() < 0.8
            row = write(
                cls,
                author,
                term=terms[-1],
                vclock=vclock,
                prev_owner=prev_owner,
                confirm_lsn=confirm_lsn,
                **({"wait_ack": True} if wait_ack else {}),
            )
            if wait_ack:
                pending[author] = row
                continue
            owner, queue = (0 if cls is Demote else author), []
            confirmed.update(vclock)
            applied_term = terms[-1]
        else:
            # A late CONFIRM of a covered PROMOTE, a no-op for the limbo.
            covered = [
                p
                for p in pending.values()
                if p.lsn <= confirmed.get(p.replica_id, 0)
            ]
            if covered and rng.random() < 0.5:
                p = pending.pop(rng.choice(covered).replica_id)
                write(Confirm, p.replica_id, confirm_lsn=p.lsn)
                continue
            # Confirm a pending PROMOTE which is not poisoned.
            authors = [
                r
                for r, p in pending.items()
                if p.term > applied_term
                and all(
                    lsn <= p.vclock.get(i, 0) for i, lsn in confirmed.items()
                )
            ]
            if not authors:
                continue
            p = pending.pop(rng.choice(authors))
            write(Confirm, p.replica_id, confirm_lsn=p.lsn)
            owner, queue = p.replica_id, []
            confirmed.update(p.vclock)
            applied_term = p.term
    return wal


def test_random(seed=0, count=1000):
    """
    Random WALs the limbo accepts: the relay must send what limbo_replay()
    commits, and restart correctly at every position.
    """
    rng = random.Random(seed)
    checked = 0
    for _ in range(count):
        wal = random_wal(rng, 25)
        try:
            expected = ids(limbo_replay(wal))
        except AssertionError:
            continue
        check(wal, expected)
        checked += 1
    assert checked > count // 2


def test_border_below_confirmed():
    """
    Node 2 writes a pending PROMOTE confirming owner 1 up to 1, but owner 1
    confirms its sync 2 before it learns about term 2. Then node 1 wins term
    3 and chains its PROMOTE over the one of node 2: it inherits border 1,
    and its vclock[1] names its own PROMOTE row, so it is not poisoned. The
    rollback from LSN 2 removes only 1:5, still in the queue: 1:2 is
    confirmed and has left it.
    """
    check(
        [
            DML(replica_id=1, lsn=1, is_sync=True),
            Promote(
                replica_id=2,
                lsn=1,
                term=2,
                vclock={1: 1, 2: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=1,
            ),
            DML(replica_id=1, lsn=2, is_sync=True),
            Confirm(replica_id=1, lsn=3, confirm_lsn=2),
            Promote(
                replica_id=1,
                lsn=4,
                term=3,
                vclock={1: 4, 2: 1},
                wait_ack=True,
                prev_owner=1,
                confirm_lsn=1,
            ),
            DML(replica_id=1, lsn=5, is_sync=True),
            Confirm(replica_id=1, lsn=6, confirm_lsn=4),
            DML(replica_id=1, lsn=7, is_sync=True),
            Confirm(replica_id=1, lsn=8, confirm_lsn=7),
        ],
        [(1, 1), (1, 2), (1, 7)],
    )


for test in [
    test_rollback_and_pending_promote,
    test_chain_legacy_promote_demote,
    test_covered_promote,
    test_self_repromote,
    test_delayed_ack,
    test_rollback_then_promote,
    test_timeout_rollbacks,
    test_poisoned_promote,
    test_old_owner_poisons_promote,
    test_restart_during_promote,
    test_restart_behind_rollback,
    test_async_after_border,
    test_promote_after_rollback,
    test_border_below_confirmed,
    test_random,
]:
    test()
