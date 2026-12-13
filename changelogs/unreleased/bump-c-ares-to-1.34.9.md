## bugfix/build

* Updated the bundled c-ares to 1.34.9, which fixes security issues reachable
  via a spoofed DNS reply, plus out-of-bounds reads triggered by a crafted
  /etc/resolv.conf or /etc/hosts (gh-12321). A request to a stuck DNS server
  now times out in roughly half the time.
