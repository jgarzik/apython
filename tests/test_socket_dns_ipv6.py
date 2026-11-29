import socket

assert socket.has_ipv6 is True

# IPv6 loopback TCP echo + 4-tuple getsockname
srv = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("::1", 0))
srv.listen(1)
host, port, flow, scope = srv.getsockname()
assert host == "::1" and port > 0 and flow == 0 and scope == 0

cli = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
cli.connect(("::1", port))
conn, addr = srv.accept()
assert addr[0] == "::1" and len(addr) == 4
cli.sendall(b"ipv6-ping")
assert conn.recv(64) == b"ipv6-ping"
cli.close()
conn.close()
srv.close()

# inet_pton / inet_ntop for IPv4 & IPv6 + errors
p4 = socket.inet_pton(socket.AF_INET, "127.0.0.1")
assert p4 == b"\x7f\x00\x00\x01"
assert socket.inet_ntop(socket.AF_INET, p4) == "127.0.0.1"

p6 = socket.inet_pton(socket.AF_INET6, "2001:db8::1")
assert len(p6) == 16
assert socket.inet_ntop(socket.AF_INET6, p6) == "2001:db8::1"

for bad_fn in (
    lambda: socket.inet_pton(socket.AF_INET, "not-an-ip"),
    lambda: socket.inet_pton(socket.AF_INET6, "not-an-ip"),
    lambda: socket.inet_pton(999, "1.2.3.4"),
):
    try:
        bad_fn()
        assert False
    except OSError:
        pass

for bad_fn in (
    lambda: socket.inet_ntop(socket.AF_INET, b"12"),
    lambda: socket.inet_ntop(socket.AF_INET6, b"12"),
    lambda: socket.inet_ntop(999, b"1234"),
):
    try:
        bad_fn()
        assert False
    except ValueError:
        pass

# getaddrinfo / getnameinfo
res4 = socket.getaddrinfo("127.0.0.1", 80, socket.AF_INET, socket.SOCK_STREAM)
assert res4[0][0] == socket.AF_INET and res4[0][4] == ("127.0.0.1", 80)
res6 = socket.getaddrinfo("::1", "http", socket.AF_INET6, socket.SOCK_STREAM)
assert res6[0][0] == socket.AF_INET6 and res6[0][4] == ("::1", 80, 0, 0)

assert socket.getnameinfo(("127.0.0.1", 80), socket.NI_NUMERICHOST | socket.NI_NUMERICSERV) == ("127.0.0.1", "80")
assert socket.getnameinfo(("::1", 443, 0, 0), socket.NI_NUMERICHOST | socket.NI_NUMERICSERV) == ("::1", "443")

# gethostbyname / gethostbyname_ex / gethostbyaddr
assert socket.gethostbyname("127.0.0.1") == "127.0.0.1"
name, aliases, addrs = socket.gethostbyname_ex("localhost")
assert "127.0.0.1" in addrs
rname, raliases, raddrs = socket.gethostbyaddr("127.0.0.1")
assert "127.0.0.1" in raddrs

try:
    socket.gethostbyname("nonexistent.invalid.")
    assert False
except socket.gaierror:
    pass

# getservbyname / getservbyport / getprotobyname
assert socket.getservbyname("http", "tcp") == 80
assert socket.getservbyport(80, "tcp") == "http"
assert socket.getprotobyname("tcp") == 6
assert socket.getprotobyname("udp") == 17
try:
    socket.getservbyport(-1)
    assert False
except OverflowError:
    pass

# Interface helpers
ifs = socket.if_nameindex()
assert len(ifs) >= 1
lo_idx = socket.if_nametoindex("lo")
assert lo_idx > 0
assert socket.if_indextoname(lo_idx) == "lo"
try:
    socket.if_nametoindex("__no_such_iface__")
    assert False
except OSError:
    pass

# htons/htonl overflow & fileno auto-detection
for fn, bad in ((socket.htons, -1), (socket.htons, 70000), (socket.htonl, -1), (socket.htonl, 1 << 32)):
    try:
        fn(bad)
        assert False
    except OverflowError:
        pass

s1 = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
s2 = socket.socket(fileno=s1.detach())
assert s2.family == socket.AF_INET6 and s2.type == socket.SOCK_DGRAM
s2.close()

# AF_UNIX abstract autobind
u = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
u.bind(b"")
aname = u.getsockname()
assert isinstance(aname, bytes) and aname.startswith(b"\x00") and len(aname) > 1
u.close()

# Extended Linux constants (unconditional across Linux CPython builds)
for cname in (
    "AF_CAN", "AF_ALG", "AF_VSOCK", "SOL_ALG", "SOL_CAN_RAW",
    "IPV6_V6ONLY", "IPV6_HOPLIMIT", "IPV6_TCLASS", "EAI_OVERFLOW",
    "IPPROTO_ICMPV6", "IPPROTO_SCTP",
):
    assert hasattr(socket, cname), cname

print("socket_dns_ipv6_ok")
