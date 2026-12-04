/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include <cstddef> // std::size_t

#include <array>       // std::array
#include <exception>   // std::terminate
#include <limits>      // std::numeric_limits
#include <memory>      // std::allocator_traits, compat::construct_at
#include <new>         // std::bad_alloc
#include <type_traits> // std::is_trivially_copyable_v
#include <utility>     // std::move

#include <usearch/basic/ram_index.hpp>

namespace unum::usearch::basic {

/**
 *  @brief A single-writer RAM graph with savepoints and immutable reader snapshots.
 *
 *  A mutation stages the new row and its reverse links in a private directory. Publication
 *  replaces its root after the last fallible step. Each snapshot retains a root in constant
 *  time. Restoring one rewinds the graph, including slot assignments, without allocating.
 *
 *  One owner serializes mutations, snapshot copies and releases. Readers share an existing
 *  const snapshot with their own metric and traversal context. A snapshot can outlive the index
 *  if the owner keeps its allocator and any borrowed payloads alive.
 *
 *  Allocator copies must be non-allocating, and allocation through any rebind returns null on
 *  failure. Allocator-aware payload construction either succeeds or reports exhaustion with
 *  @c std::bad_alloc in exception-enabled builds. Payloads move only when the graph can publish.
 */
template <typename value_type_, typename key_type_, typename node_id_type_, typename distance_type_,
          typename allocator_type_>
    requires value<value_type_> && (compat::same_as<node_id_type_, u32_t> || compat::same_as<node_id_type_, u64_t>)
struct transactional_ram_index {

    using value_t = value_type_;
    using key_t = key_type_;
    using distance_t = distance_type_;
    using allocator_t = allocator_type_;
    using node_id_t = node_id_type_;
    using scored_node_t = scored_node<node_id_t, distance_t>;

    static_assert(std::is_trivially_copyable_v<key_t>, "Graph keys must be trivially copyable");

    template <typename scratch_allocator_type_>
    using traversal_context_over = traversal_context<node_id_t, distance_t, scratch_allocator_type_>;
    using traversal_context_t = traversal_context_over<allocator_t>;

    /** The highest ID is reserved as a sentinel by the traversal's visited set. */
    static constexpr node_id_t missing_k = (std::numeric_limits<node_id_t>::max)();

    struct config_t {

        /** Maximum outgoing edges per node. */
        std::size_t connectivity = connectivity_32_k;

        /** Maximum number of published slots, including slots the owner can reuse. */
        node_id_t node_limit = missing_k;
    };

    /** Checked between scoring candidates and before publication. Callbacks may carry a deadline
     *  or work limit. They must return without throwing or reentering the writer. */
    struct cancellation_t {
        continuation_t (*poll)(void*) noexcept = nullptr;
        void* context = nullptr;

        bool requested() const noexcept { return poll && poll(context) == continuation_t::cancel_k; }
    };

    struct operation_t {

        /** Walk breadth. Zero derives from the connectivity. */
        std::size_t expansion_factor = 0;

        cancellation_t cancellation {};

        /** Rank snapshot routing candidates in a bounded heap. Matches stay sorted. */
        bool heap_routing = false;
    };

    /** Optional result admission. Rejected rows still route an approximate walk. */
    struct admit_all_t {
        bool operator()(node_id_t, key_t const&, value_t const&) const noexcept { return true; }
    };

    /** The row visible through a snapshot. Its views borrow from that snapshot. */
    struct node_view_t {
        key_t const* key = nullptr;
        value_t const* value = nullptr;
        compat::span<node_id_t const> neighbors;
    };

  private:
    using walk_index_t = ram_index<value_t, key_t, node_id_t, distance_t>;

    template <typename element_type_>
    using rebound_allocator = typename std::allocator_traits<allocator_t>::template rebind_alloc<element_type_>;

    /** A walk only reads its furthest routing distance, while the frontier holds the IDs to
     *  expand. Borrow the empty results buffer's reserved storage until the walk ends. */
    struct routing_heap_t {
        scored_node_t* elements;
        std::size_t count = 0;

        bool empty() const noexcept { return !count; }
        std::size_t size() const noexcept { return count; }
        scored_node_t const& top() const noexcept { return elements[0]; }

        bool insert(scored_node_t candidate, std::size_t limit) noexcept {
            typename scored_node_t::closer_t const less;
            if (count != limit) {
                std::size_t position = count++;
                compat::construct_at(elements + position, candidate);
                while (position) {
                    std::size_t const parent = (position - 1) / 2;
                    if (!less(elements[parent], candidate)) break;
                    elements[position] = elements[parent];
                    position = parent;
                }
                elements[position] = candidate;
                return true;
            }
            if (!less(candidate, top())) return false;

            // Replace one furthest member and move the new value down to restore the heap.
            std::size_t position = 0;
            while (position < count / 2) {
                std::size_t child = 2 * position + 1;
                if (child + 1 < count && less(elements[child], elements[child + 1])) ++child;
                if (!less(candidate, elements[child])) break;
                elements[position] = elements[child];
                position = child;
            }
            elements[position] = candidate;
            return true;
        }
    };

    static constexpr unsigned directory_bits_k = 5;
    static constexpr unsigned directory_width_k = 1u << directory_bits_k;

    /** A snapshot can outlive its writer, so an address could identify a different index later. */
    alignas(sizeof(u64_t)) inline static u64_t last_owner_id_ = 0;

    static u64_t claim_owner_id_() noexcept {
        constexpr u64_t limit = (std::numeric_limits<u64_t>::max)();
        u64_t const previous = standard_atomic_ref<u64_t> {last_owner_id_}.fetch_add_if_at_most(
            1, limit, std::memory_order_relaxed);
        if (previous == limit) std::terminate();
        return previous + 1;
    }

    /** Payloads are shared when an insertion replaces only a row's links. */
    struct entry_t {
        std::size_t references = 1;
        key_t key;
        value_t value;

        entry_t(key_t identity, allocator_t const& allocator)
            : key(identity), value(std::make_obj_using_allocator<value_t>(allocator)) {}
    };

    struct row_t {
        std::size_t references = 1;
        entry_t* entry;
        growing_buffer<node_id_t, allocator_t> neighbors;

        row_t(entry_t& stored, allocator_t const& allocator) noexcept : entry(&stored), neighbors(allocator) {
            ++entry->references;
        }
    };

    /** Child pointers name pages above level zero and rows at level zero. */
    struct page_t {
        std::size_t references = 1;
        std::array<void*, directory_width_k> children {};
    };

    template <typename element_type_, typename... argument_types_>
    static element_type_* allocate_(allocator_t const& allocator, argument_types_&&... arguments) noexcept {
        rebound_allocator<element_type_> rebound {allocator};
        element_type_* element = rebound.allocate(1);
        if (!element) return nullptr;
#if defined(__cpp_exceptions) || defined(_CPPUNWIND)
        try {
#endif
            compat::construct_at(element, std::forward<argument_types_>(arguments)...);
#if defined(__cpp_exceptions) || defined(_CPPUNWIND)
        }
        catch (std::bad_alloc const&) {
            rebound.deallocate(element, 1);
            return nullptr;
        }
#endif
        return element;
    }

    template <typename element_type_>
    static void free_(element_type_* element, allocator_t const& allocator) noexcept {
        std::destroy_at(element);
        rebound_allocator<element_type_> rebound {allocator};
        rebound.deallocate(element, 1);
    }

    static void release_entry_(entry_t* entry, allocator_t const& allocator) noexcept {
        if (!--entry->references) free_(entry, allocator);
    }

    static void release_row_(row_t* row, allocator_t const& allocator) noexcept {
        if (!row || --row->references) return;
        release_entry_(row->entry, allocator);
        free_(row, allocator);
    }

    static void release_page_(page_t* page, unsigned level, allocator_t const& allocator) noexcept {
        if (!page || --page->references) return;
        for (void* child : page->children)
            if (level) release_page_(static_cast<page_t*>(child), level - 1, allocator);
            else release_row_(static_cast<row_t*>(child), allocator);
        free_(page, allocator);
    }

    static unsigned child_slot_(node_id_t node, unsigned level) noexcept {
        return (node >> (level * directory_bits_k)) & (directory_width_k - 1);
    }

    /** Makes just the page on this path writable. Shared children keep their own references. */
    static status_t prepare_page_(page_t*& page, unsigned level, allocator_t const& allocator) noexcept {
        if (!page) {
            page = allocate_<page_t>(allocator);
            return page ? status_t::success_k : status_t::bad_alloc_k;
        }
        if (page->references == 1) return status_t::success_k;

        page_t* copy = allocate_<page_t>(allocator);
        if (!copy) return status_t::bad_alloc_k;
        copy->children = page->children;
        for (void* child : copy->children) {
            if (!child) continue;
            if (level) ++static_cast<page_t*>(child)->references;
            else ++static_cast<row_t*>(child)->references;
        }
        --page->references;
        page = copy;
        return status_t::success_k;
    }

    static status_t put_row_(page_t*& page, unsigned level, node_id_t node, row_t& row,
                             allocator_t const& allocator) noexcept {
        if (status_t const prepared = prepare_page_(page, level, allocator); failed(prepared)) return prepared;
        void*& slot = page->children[child_slot_(node, level)];
        if (!level) {
            ++row.references;
            release_row_(static_cast<row_t*>(slot), allocator);
            slot = &row;
            return status_t::success_k;
        }
        page_t* child = static_cast<page_t*>(slot);
        status_t const stored = put_row_(child, level - 1, node, row, allocator);
        slot = child;
        return stored;
    }

    template <typename metric_type_>
    struct controlled_metric {
        metric_type_& metric;
        cancellation_t cancellation;
        status_t status = status_t::success_k;
        std::size_t staged = 0;

        bool stopped() noexcept {
            if (succeeded(status) && cancellation.requested()) status = status_t::cancelled_k;
            return failed(status);
        }

        template <typename query_type_>
        void reset(query_type_ const& query) noexcept {
            staged = 0;
            metric.reset(query);
        }

        metric_staging_t push(value_t const& value) noexcept {
            if (stopped()) return metric_staging_t::refused_k;
            metric_staging_t const accepted = metric.push(value);
            if (accepted == metric_staging_t::staged_k) ++staged;
            else if (!staged) status = status_t::bad_alloc_k;
            return accepted;
        }

        void drain(compat::span<distance_t> distances, distance_t radius) noexcept {
            if (!distances.empty()) metric.drain(distances, radius);
            staged = 0;
        }
    };

    static status_t check_breadth_(std::size_t breadth, std::size_t connectivity) noexcept {
        if (!connectivity) return status_t::config_mismatch_k;
        // Both the visited table (breadth * degree) and the ranking buffers round their capacities.
        constexpr std::size_t limit = (std::numeric_limits<std::size_t>::max)() / (8 * sizeof(scored_node_t));
        if (connectivity > limit || breadth > limit / connectivity) return status_t::overflow_k;
        return status_t::success_k;
    }

  public:
    /** Copy or destroy on the owner thread. Searches may run concurrently on borrowed const
     *  snapshots while the owner serializes writes. */
    class snapshot_t {
      public:
        using distance_t = distance_type_;

      private:
        friend struct transactional_ram_index;
        friend walk_index_t;

        page_t* root_ = nullptr;
        node_id_t size_ = 0;
        unsigned level_ = 0;
        config_t config_;
        allocator_t allocator_;
        u64_t owner_id_;

        snapshot_t(config_t config, allocator_t const& allocator, u64_t owner_id) noexcept
            : config_(config), allocator_(allocator), owner_id_(owner_id) {}

        row_t const& row_(node_id_t node) const noexcept {
            page_t const* page = root_;
            for (unsigned level = level_; level; --level)
                page = static_cast<page_t const*>(page->children[child_slot_(node, level)]);
            return *static_cast<row_t const*>(page->children[child_slot_(node, 0)]);
        }

        status_t store_row_(node_id_t node, row_t& row) noexcept {
            unsigned level = 0;
            for (node_id_t remaining = node >> directory_bits_k; remaining; remaining >>= directory_bits_k) ++level;
            if (level > level_) {
                page_t* root = allocate_<page_t>(allocator_);
                if (!root) return status_t::bad_alloc_k;
                root->children[0] = root_;
                root_ = root;
                level_ = level;
            }
            return put_row_(root_, level_, node, row, allocator_);
        }

        template <synchronization_t synchronization_, typename context_type_>
        expected<std::size_t> copy_neighbors_(node_id_t node, context_type_& context) const noexcept {
            static_assert(synchronization_ == synchronization_t::immutable_k);
            auto const& neighbors = row_(node).neighbors;
            std::size_t const bound = context.staged_ids.size() + neighbors.size();
            if (status_t const reserved = context.staged_ids.reserve(bound); failed(reserved)) return {0, reserved};
            if (status_t const reserved = context.staged_distances.reserve(bound); failed(reserved))
                return {0, reserved};
            for (node_id_t neighbor : neighbors) context.staged_ids.push_back_reserved(neighbor);
            return {neighbors.size(), status_t::success_k};
        }

        void prefetch_node_(node_id_t) const noexcept {}

        template <typename predicate_type_, typename context_type_>
        struct result_filter {
            snapshot_t const& graph;
            predicate_type_ const& predicate;
            context_type_& context;
            std::size_t limit;

            walk_demand_t absorb(compat::span<node_id_t const> ids, compat::span<distance_t const> distances) noexcept {
                for (std::size_t position = 0; position != ids.size(); ++position) {
                    node_id_t const id = ids[position];
                    entry_t const& entry = *graph.row_(id).entry;
                    if (!predicate(id, entry.key, entry.value)) continue;
                    [[maybe_unused]] bool const kept = context.admitted.insert({id, distances[position]}, limit);
                }
                return walk_demand_t::continue_k;
            }
        };

      public:
        snapshot_t(snapshot_t const& other) noexcept
            : root_(other.root_), size_(other.size_), level_(other.level_), config_(other.config_),
              allocator_(other.allocator_), owner_id_(other.owner_id_) {
            if (root_) ++root_->references;
        }

        snapshot_t(snapshot_t&& other) noexcept
            : root_(std::exchange(other.root_, nullptr)), size_(std::exchange(other.size_, 0)), level_(other.level_),
              config_(other.config_), allocator_(std::move(other.allocator_)),
              owner_id_(std::exchange(other.owner_id_, 0)) {}

        snapshot_t& operator=(snapshot_t const& other) noexcept {
            snapshot_t shared {other};
            return *this = std::move(shared);
        }

        snapshot_t& operator=(snapshot_t&& other) noexcept {
            std::swap(root_, other.root_);
            std::swap(size_, other.size_);
            std::swap(level_, other.level_);
            std::swap(config_, other.config_);
            std::swap(allocator_, other.allocator_);
            std::swap(owner_id_, other.owner_id_);
            return *this;
        }

        ~snapshot_t() noexcept { release_page_(root_, level_, allocator_); }

        node_id_t size() const noexcept { return size_; }

        expected<node_view_t> at(node_id_t node) const noexcept {
            if (node >= size_) return {{}, status_t::malformed_k};
            row_t const& row = row_(node);
            return {{&row.entry->key, &row.entry->value, row.neighbors}, status_t::success_k};
        }

        /** Borrow the payload for a selector's admitted node ID. */
        value_t const& published_value_of(node_id_t node) const noexcept { return row_(node).entry->value; }

        /**
         *  @brief Walk the snapshot. Results are in ascending distance in @c context.results.
         *
         *  The predicate receives the slot and const references to the key and payload. It controls
         *  admission to the results. On cancellation or failure the result buffer is empty.
         */
        template <typename metric_type_, typename scratch_allocator_type_, typename query_type_ = value_t,
                  typename predicate_type_ = admit_all_t>
            requires metric<metric_type_, value_t, distance_t> && query<query_type_, metric_type_, value_t> &&
                     std::is_invocable_v<predicate_type_ const&, node_id_t const&, key_t const&, value_t const&>
        status_t search(query_type_ const& query, std::size_t wanted, metric_type_& metric,
                        traversal_context_over<scratch_allocator_type_>& context, operation_t options = {},
                        predicate_type_ const& predicate = {}) const noexcept {
            context.results.clear();
            context.admitted.clear();
            if (options.cancellation.requested()) return status_t::cancelled_k;
            if (!wanted || !size_) return status_t::success_k;
            std::size_t const breadth = max_of(
                wanted, options.expansion_factor ? options.expansion_factor : config_.connectivity * 2);
            if (status_t const valid = check_breadth_(breadth, config_.connectivity); failed(valid)) return valid;
            // Each slot is ranked once. Raw neighbor copies reserve their own span.
            std::size_t const reserve = min_of(breadth, static_cast<std::size_t>(size_));
            if (status_t const reserved = walk_index_t::reserve_traversal(context, config_.connectivity, {reserve});
                failed(reserved))
                return reserved;

            controlled_metric<metric_type_> scoring {metric, options.cancellation};
            traversal_stats_t const before = context.telemetry;
            context.frontier.clear();
            context.visited.clear();
            result_filter<predicate_type_, traversal_context_over<scratch_allocator_type_>> filter {
                *this, predicate, context, breadth};
            typename walk_index_t::snapshot_admission_t const admission {size_};
            if (options.heap_routing) {
                routing_heap_t routing {context.results.data()};
                walk_index_t::template search_around_ranked_in_<synchronization_t::immutable_k>(
                    *this, query, scoring, admission, breadth, config_.connectivity, context.admitted, context, routing,
                    filter);
            }
            else {
                walk_index_t::template search_around_in_<synchronization_t::immutable_k>(
                    *this, query, scoring, admission, breadth, config_.connectivity, context.admitted, context, filter);
            }
            context.results.clear();
            if (scoring.stopped()) return scoring.status;
            if (context.telemetry.saturated_walks != before.saturated_walks) return status_t::bad_alloc_k;
            context.admitted.shrink(wanted);
            std::swap(context.results, context.admitted);
            return status_t::success_k;
        }
    };

    explicit transactional_ram_index(allocator_t const& allocator, config_t config = {}) noexcept
        : published_graph_(config, allocator, claim_owner_id_()) {}

    transactional_ram_index(transactional_ram_index const&) = delete;
    transactional_ram_index& operator=(transactional_ram_index const&) = delete;

    node_id_t size() const noexcept { return published_graph_.size(); }

    /** Capture the published rows and their links. Does not copy rows or allocate. */
    snapshot_t snapshot() const noexcept { return published_graph_; }

    /** Rewind to a snapshot from this index. Other retained snapshots keep their own rows. */
    status_t restore(snapshot_t const& savepoint) noexcept {
        if (savepoint.owner_id_ != published_graph_.owner_id_) return status_t::config_mismatch_k;
        published_graph_ = savepoint;
        return status_t::success_k;
    }

    /** Append one slot. Failure leaves the payload and published graph untouched. */
    template <typename metric_type_, typename scratch_allocator_type_>
        requires metric<metric_type_, value_t, distance_t>
    expected<node_id_t> insert(key_t key, value_t&& value, metric_type_& metric,
                               traversal_context_over<scratch_allocator_type_>& context,
                               operation_t options = {}) noexcept {
        node_id_t const node = size();
        if (node == published_graph_.config_.node_limit) return {missing_k, status_t::overflow_k};
        status_t const status = write_(node, key, value, metric, context, options);
        return {succeeded(status) ? node : missing_k, status};
    }

    /** Reuse a published slot that the caller has reclaimed. Failure leaves its key, payload and
     *  edges untouched. Older snapshots keep the previous slot contents. */
    template <typename metric_type_, typename scratch_allocator_type_>
        requires metric<metric_type_, value_t, distance_t>
    status_t replace(node_id_t node, key_t key, value_t&& value, metric_type_& metric,
                     traversal_context_over<scratch_allocator_type_>& context, operation_t options = {}) noexcept {
        if (node >= size()) return status_t::malformed_k;
        return write_(node, key, value, metric, context, options);
    }

  private:
    snapshot_t published_graph_;

    /** The new payload stays with the caller while the metric scores its staged slot. */
    struct pending_value_t {
        using distance_t = distance_type_;
        snapshot_t const& graph;
        node_id_t node;
        value_t const& value;

        value_t const& published_value_of(node_id_t candidate) const noexcept {
            return candidate == node ? value : graph.published_value_of(candidate);
        }
    };

    static status_t stage_row_(snapshot_t& staged, node_id_t node, entry_t& entry,
                               compat::span<node_id_t const> neighbors) noexcept {
        row_t* row = allocate_<row_t>(staged.allocator_, entry, staged.allocator_);
        if (!row) return status_t::bad_alloc_k;
        status_t status = row->neighbors.reserve_exactly(neighbors.size());
        if (succeeded(status)) {
            for (node_id_t neighbor : neighbors) row->neighbors.push_back_reserved(neighbor);
            status = staged.store_row_(node, *row);
        }
        release_row_(row, staged.allocator_);
        return status;
    }

    template <typename metric_type_, typename context_type_>
    static status_t back_link_(snapshot_t& staged, node_id_t neighbor, pending_value_t const& pending,
                               controlled_metric<metric_type_>& scoring, context_type_& context,
                               keep_diverse_t selector) noexcept {
        if (scoring.stopped()) return scoring.status;
        row_t const& row = staged.row_(neighbor);
        for (node_id_t existing : row.neighbors)
            if (existing == pending.node) return status_t::success_k;

        auto& candidates = context.staged_ids;
        candidates.clear();
        for (node_id_t existing : row.neighbors) candidates.push_back_reserved(existing);
        candidates.push_back_reserved(pending.node);
        if (candidates.size() > selector.connectivity) {
            context.results.clear();
            for (std::size_t first = 0; first != candidates.size();) {
                scoring.reset(row.entry->value);
                std::size_t next = first;
                while (next != candidates.size() &&
                       scoring.push(pending.published_value_of(candidates[next])) == metric_staging_t::staged_k)
                    ++next;
                drain_round(scoring, next - first, context, unbounded_radius<distance_t>());
                if (scoring.stopped()) return scoring.status;
                for (std::size_t position = first; position != next; ++position)
                    context.results.insert_reserved({candidates[position], context.staged_distances[position - first]});
                first = next;
            }
            selector(pending, scoring, context);
            if (scoring.stopped()) return scoring.status;
            candidates.clear();
            for (scored_node_t const& selected : context.selected_neighbors)
                candidates.push_back_reserved(selected.node_id);
        }
        return stage_row_(staged, neighbor, *row.entry, candidates);
    }

    template <typename metric_type_, typename context_type_>
    status_t write_(node_id_t node, key_t key, value_t& value, metric_type_& metric, context_type_& context,
                    operation_t options) noexcept {
        controlled_metric<metric_type_> scoring {metric, options.cancellation};
        if (scoring.stopped()) return scoring.status;
        keep_diverse_t const selector {published_graph_.config_.connectivity};
        std::size_t const breadth = max_of(options.expansion_factor, selector.connectivity);
        if (status_t const valid = check_breadth_(breadth, selector.connectivity); failed(valid)) return valid;

        // The replaced slot can route the walk but cannot select itself as a neighbor.
        auto const admits = [node](node_id_t candidate, key_t const&, value_t const&) noexcept {
            return candidate != node;
        };
        if (status_t const found = published_graph_.search(value, breadth, metric, context, options, admits);
            failed(found))
            return found;
        if (status_t const reserved = walk_index_t::reserve_traversal(context, selector.connectivity, {breadth});
            failed(reserved))
            return reserved;
        selector(published_graph_, scoring, context);
        if (scoring.stopped()) return scoring.status;

        context.reverse_ids.clear();
        for (scored_node_t const& selected : context.selected_neighbors)
            context.reverse_ids.push_back_reserved(selected.node_id);

        snapshot_t staged {published_graph_};
        entry_t* entry = allocate_<entry_t>(staged.allocator_, key, staged.allocator_);
        if (!entry) return status_t::bad_alloc_k;
        status_t const stored = stage_row_(staged, node, *entry, context.reverse_ids);
        release_entry_(entry, staged.allocator_);
        if (failed(stored)) return stored;

        pending_value_t const pending {staged, node, value};
        for (node_id_t neighbor : context.reverse_ids)
            if (status_t const linked = back_link_(staged, neighbor, pending, scoring, context, selector);
                failed(linked))
                return linked;
        if (scoring.stopped()) return scoring.status;
        entry->value = std::move(value);
        if (node == staged.size_) ++staged.size_;
        published_graph_ = std::move(staged);
        return status_t::success_k;
    }
};

} // namespace unum::usearch::basic
