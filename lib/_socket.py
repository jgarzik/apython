"""_socket - the sockets module, assembled from its two halves.

CPython implements all of _socket in C.  Here the syscalls are assembly, in
the builtin module _socketcore, and everything above them is this file, which
presents itself to the stdlib as `_socket`: CPython's own Lib/socket.py
imports it unchanged and subclasses the socket type below.

The line between the halves is the sockaddr.  _socketcore takes and returns
the raw bytes the kernel wants and wraps the libc resolver/inet/interface
functions; the packing and parsing for AF_INET, AF_INET6, and AF_UNIX are
here, where a family is a few lines rather than a new struct.
"""

import _socketcore as _c

# The constants are the platform's, and the platform is Linux; _socketcore
# carries them because that is where the ABI is known.  Skip select/epoll and
# raw errno constants that _socketcore shares with select.py.
_SKIP_CORE_CONSTS = frozenset(("EAGAIN", "EBADF", "EINPROGRESS"))
for _name in dir(_c):
    if ((_name.isupper() or _name == "AF_DECnet")
            and not _name.startswith(("EPOLL", "POLL"))
            and _name not in _SKIP_CORE_CONSTS):
        globals()[_name] = getattr(_c, _name)
del _name, _SKIP_CORE_CONSTS

error = OSError
timeout = TimeoutError

BDADDR_ANY = "00:00:00:00:00:00"
BDADDR_LOCAL = "00:00:00:FF:FF:FF"


class gaierror(OSError):
    """Address-related error from getaddrinfo()."""


class herror(OSError):
    """Address-related error from gethostbyname_ex() / gethostbyaddr()."""


def _probe_ipv6():
    try:
        fd = _c.socket(AF_INET6, SOCK_STREAM | SOCK_CLOEXEC, 0)
    except OSError:
        return False
    try:
        _c.close(fd)
    except OSError:
        pass
    return True


has_ipv6 = _probe_ipv6()
del _probe_ipv6

_GLOBAL_DEFAULT_TIMEOUT = None


def _as_timeout(t):
    if t is None:
        return None
    if isinstance(t, (str, bytes, bytearray)):
        raise TypeError("a real number is required, not %s" % type(t).__name__)
    t = float(t)
    if t < 0:
        raise ValueError("Timeout value out of range")
    return t


def getdefaulttimeout():
    return _GLOBAL_DEFAULT_TIMEOUT


def setdefaulttimeout(t):
    global _GLOBAL_DEFAULT_TIMEOUT
    _GLOBAL_DEFAULT_TIMEOUT = _as_timeout(t)


def gethostname():
    import sys
    sys.audit("socket.gethostname")
    return _c.gethostname()


def sethostname(name):
    import sys as _sys_audit
    if isinstance(name, str):
        name = name.encode("utf-8")
    _sys_audit.audit("socket.sethostname", name)
    _c.sethostname(name)


def if_nameindex():
    return _c.if_nameindex()


def if_nametoindex(name):
    if isinstance(name, str):
        name = name.encode("utf-8")
    return _c.if_nametoindex(name)


def if_indextoname(index):
    return _c.if_indextoname(index)


def dup(fd):
    newfd = _c.dup(fd)
    try:
        import os
        os.set_inheritable(newfd, False)
    except Exception:
        pass
    return newfd


def close(fd):
    _c.close(fd)


# ---------------------------------------------------------------- byte order

def _index_int(x):
    if isinstance(x, bool):
        return int(x)
    if isinstance(x, int):
        return x
    idx = getattr(type(x), "__index__", None)
    if idx is not None:
        return idx(x)
    raise TypeError("'%s' object cannot be interpreted as an integer" % type(x).__name__)


def _c_int(x):
    v = _index_int(x)
    if v < -0x80000000 or v > 0x7FFFFFFF:
        raise OverflowError("Python int too large to convert to C int")
    return v


def _c_long(x):
    v = _index_int(x)
    if v < -0x8000000000000000 or v > 0x7FFFFFFFFFFFFFFF:
        raise OverflowError("Python int too large to convert to C long")
    return v


def htons(x):
    x = _index_int(x)
    if x < 0 or x > 0xFFFF:
        raise OverflowError("can't convert negative int to unsigned" if x < 0 else "int too large to convert")
    return ((x & 0xFF) << 8) | (x >> 8)


def htonl(x):
    x = _index_int(x)
    if x < 0 or x > 0xFFFFFFFF:
        raise OverflowError("can't convert negative int to unsigned" if x < 0 else "int too large to convert")
    return (((x & 0xFF) << 24) | ((x & 0xFF00) << 8) |
            ((x >> 8) & 0xFF00) | (x >> 24))


ntohs = htons
ntohl = htonl


# ------------------------------------------------------------------ addresses

def _aton_part(text):
    """One field of an inet_aton address: decimal, octal or hex, as C does."""
    if not text:
        raise OSError("illegal IP address string passed to inet_aton")
    try:
        if text[:2].lower() == "0x":
            return int(text[2:], 16)
        if text[0] == "0" and len(text) > 1:
            return int(text[1:], 8)
        return int(text, 10)
    except ValueError:
        raise OSError("illegal IP address string passed to inet_aton")


def inet_aton(ip):
    """A dotted address as the four bytes the kernel stores.

    Not only the quad: inet_aton's short forms are part of its contract, and
    the last field takes over what the missing ones would have held -- "1.2.3"
    is 1.2.0.3 and "127.1" is 127.0.0.1.  argparse and half the network tools
    in the stdlib inherit that from it.
    """
    if not isinstance(ip, str):
        raise TypeError("inet_aton() argument 1 must be str, not %s"
                        % (type(ip).__name__,))
    parts = ip.split(".")
    if len(parts) > 4:
        raise OSError("illegal IP address string passed to inet_aton")
    values = [_aton_part(p) for p in parts]
    last = values.pop()
    if last < 0 or last >= 1 << (8 * (4 - len(values))):
        raise OSError("illegal IP address string passed to inet_aton")
    out = []
    for v in values:
        if v > 255 or v < 0:
            raise OSError("illegal IP address string passed to inet_aton")
        out.append(v)
    while len(out) < 4:
        shift = 8 * (3 - len(out))
        out.append((last >> shift) & 0xFF)
    return bytes(out)


def inet_ntoa(packed):
    if len(packed) != 4:
        raise OSError("packed IP wrong length for inet_ntoa")
    return "%d.%d.%d.%d" % (packed[0], packed[1], packed[2], packed[3])


def inet_pton(family, ip):
    if isinstance(ip, bytes):
        raise TypeError("inet_pton() argument 2 must be str, not bytes")
    if not isinstance(ip, str):
        raise TypeError("inet_pton() argument 2 must be str, not %s" % type(ip).__name__)
    return _c.inet_pton(family, ip)


def inet_ntop(family, packed):
    return _c.inet_ntop(family, packed)


def _encode_idna(name):
    if name is None:
        return None
    if isinstance(name, (bytes, bytearray)):
        return bytes(name)
    if not isinstance(name, str):
        raise TypeError("must be str, bytes, or None, not %s" % type(name).__name__)
    try:
        return name.encode("ascii")
    except UnicodeEncodeError:
        return name.encode("idna")


def _resolve_v4(host):
    """Resolve an AF_INET host (str or bytes) to 4 packed address bytes."""
    if host is None:
        raise TypeError("host must be str, bytes, or bytearray")
    if isinstance(host, (bytes, bytearray)):
        host_b = bytes(host)
        if host_b == b"":
            return b"\x00\x00\x00\x00"
        if host_b == b"<broadcast>":
            return b"\xff\xff\xff\xff"
        try:
            host_s = host_b.decode("ascii")
        except UnicodeDecodeError:
            host_s = None
    elif isinstance(host, str):
        if host == "":
            return b"\x00\x00\x00\x00"
        if host == "<broadcast>":
            return b"\xff\xff\xff\xff"
        host_s = host
        host_b = _encode_idna(host)
    else:
        raise TypeError("host must be str, bytes, or bytearray")
    if host_s is not None:
        try:
            return _c.inet_pton(AF_INET, host_s)
        except OSError:
            pass
    rc, res = _c.getaddrinfo(host_b, None, AF_INET, 0, 0, 0)
    if rc != 0:
        raise gaierror(rc, res)
    if not res:
        raise gaierror(EAI_NONAME, "Name or service not known")
    raw = res[0][4]
    return raw[4:8]


def _resolve_v6(host, scope_id):
    """Resolve an AF_INET6 host (str or bytes) -> (16 packed bytes, scope_id)."""
    if host is None:
        raise TypeError("host must be str, bytes, or bytearray")
    if isinstance(host, (bytes, bytearray)):
        host_b = bytes(host)
        if host_b == b"":
            return (bytes(16), scope_id)
        try:
            host_s = host_b.decode("ascii")
        except UnicodeDecodeError:
            host_s = None
    elif isinstance(host, str):
        if host == "":
            return (bytes(16), scope_id)
        host_s = host
        host_b = _encode_idna(host)
    else:
        raise TypeError("host must be str, bytes, or bytearray")
    if host_s is not None and "%" not in host_s:
        try:
            return (_c.inet_pton(AF_INET6, host_s), scope_id)
        except OSError:
            pass
    rc, res = _c.getaddrinfo(host_b, None, AF_INET6, 0, 0, 0)
    if rc != 0:
        raise gaierror(rc, res)
    if not res:
        raise gaierror(EAI_NONAME, "Name or service not known")
    raw = res[0][4]
    res_scope = raw[24] | (raw[25] << 8) | (raw[26] << 16) | (raw[27] << 24)
    if scope_id == 0:
        scope_id = res_scope
    return (raw[8:24], scope_id)


def gethostbyname(host):
    import sys as _sys_audit
    _sys_audit.audit("socket.gethostbyname", host)
    packed = _resolve_v4(host)
    return inet_ntoa(packed)


def gethostbyname_ex(host):
    import sys as _sys_audit
    _sys_audit.audit("socket.gethostbyname", host)
    if isinstance(host, str):
        if host == "":
            host_b = gethostname().encode("utf-8")
        elif host == "<broadcast>":
            return ("255.255.255.255", [], ["255.255.255.255"])
        else:
            host_b = _encode_idna(host)
    elif isinstance(host, (bytes, bytearray)):
        host_b = bytes(host)
        if host_b == b"":
            host_b = gethostname().encode("utf-8")
        elif host_b == b"<broadcast>":
            return ("255.255.255.255", [], ["255.255.255.255"])
    else:
        raise TypeError("gethostbyname_ex() argument must be str or bytes")
    rc, res = _c.gethostbyname_ex(host_b)
    if rc != 0:
        # Match CPython: verify via getaddrinfo when gethostbyname_r fails so
        # unknown hostnames raise gaierror while empty/no-data raises herror.
        if host == "" or host == b"":
            raise herror(rc, res)
        grc, gmsg = _c.getaddrinfo(host_b, None, AF_INET, 0, 0, 0)
        if grc != 0:
            raise gaierror(grc, gmsg)
        raise herror(rc, res)
    name, aliases, raw_addrs = res
    addrs = [inet_ntoa(a) for a in raw_addrs if len(a) == 4]
    return (name, aliases, addrs)


def gethostbyaddr(ip):
    import sys as _sys_audit
    _sys_audit.audit("socket.gethostbyaddr", ip)
    if isinstance(ip, str):
        ip_b = _encode_idna(ip)
        ip_s = ip
    elif isinstance(ip, (bytes, bytearray)):
        ip_b = bytes(ip)
        try:
            ip_s = ip_b.decode("ascii")
        except UnicodeDecodeError:
            ip_s = None
    else:
        raise TypeError("gethostbyaddr() argument must be str or bytes")
    family = None
    packed = None
    if ip_s == "":
        ip_b = gethostname().encode("utf-8")
        ip_s = None
    if ip_s is not None:
        try:
            packed = _c.inet_pton(AF_INET, ip_s)
            family = AF_INET
        except OSError:
            try:
                packed = _c.inet_pton(AF_INET6, ip_s)
                family = AF_INET6
            except OSError:
                pass
    if packed is None:
        grc, gres = _c.getaddrinfo(ip_b, None, AF_UNSPEC, 0, 0, 0)
        if grc != 0:
            raise gaierror(grc, gres)
        if not gres:
            raise gaierror(EAI_NONAME, "Name or service not known")
        family = gres[0][0]
        raw = gres[0][4]
        if family == AF_INET:
            packed = raw[4:8]
        elif family == AF_INET6:
            packed = raw[8:24]
        else:
            raise herror(1, "Unknown host")
    rc, res = _c.gethostbyaddr(packed, family)
    if rc != 0:
        raise herror(rc, res)
    name, aliases, raw_addrs = res
    addrs = [_c.inet_ntop(family, a) for a in raw_addrs]
    return (name, aliases, addrs)


def getservbyname(name, proto=None):
    import sys as _sys_audit
    _sys_audit.audit("socket.getservbyname", name, proto)
    port = _c.getservbyname(name, proto)
    if port is None:
        raise OSError("service/proto not found")
    return port


def getservbyport(port, proto=None):
    import sys as _sys_audit
    _sys_audit.audit("socket.getservbyport", port, proto)
    name = _c.getservbyport(port, proto)
    if name is None:
        raise OSError("port/proto not found")
    return name


def getprotobyname(name):
    proto = _c.getprotobyname(name)
    if proto is None:
        raise OSError("protocol not found")
    return proto


def _port_number(port):
    if port is None:
        return 0
    if isinstance(port, float):
        raise TypeError("'float' object cannot be interpreted as an integer")
    if isinstance(port, bytes):
        port = port.decode("ascii")
    if isinstance(port, str):
        if port.isdigit():
            return int(port)
        return getservbyname(port)
    return int(port)


def getaddrinfo(host, port, family=0, type=0, proto=0, flags=0):
    import sys as _sys_audit
    _sys_audit.audit("socket.getaddrinfo", host, port, family, type, proto)
    host_arg = _encode_idna(host) if host is not None else None
    if port is None:
        port_arg = None
    elif isinstance(port, (bytes, bytearray)):
        port_arg = bytes(port)
    elif isinstance(port, str):
        port_arg = port.encode("utf-8")
    elif isinstance(port, int):
        port_arg = str(int(port))
    else:
        raise gaierror(EAI_SERVICE, "Int or String expected")
    rc, res = _c.getaddrinfo(host_arg, port_arg, family, type, proto, flags)
    if rc != 0:
        raise gaierror(rc, res)
    out = []
    for fam, socktype, pr, canon, raw in res:
        out.append((fam, socktype, pr, canon, _unpack_addr(raw)))
    return out


def getnameinfo(sockaddr, flags):
    import sys as _sys_audit
    if not isinstance(sockaddr, tuple):
        raise TypeError("getnameinfo() argument 1 must be a tuple")
    _sys_audit.audit("socket.getnameinfo", sockaddr)
    n = len(sockaddr)
    if not (2 <= n <= 4):
        raise TypeError("illegal sockaddr argument")
    host = sockaddr[0]
    port = sockaddr[1]
    if not isinstance(host, str):
        raise TypeError("sockaddr resolved to non-str")
    port = _index_int(port)
    if port < 0 or port > 0xFFFF:
        raise OverflowError("getnameinfo(): port must be 0-65535.")
    flowinfo = _index_int(sockaddr[2]) if n >= 3 else 0
    scope_id = _index_int(sockaddr[3]) if n >= 4 else 0
    if flowinfo < 0 or flowinfo > 0xFFFFF:
        raise OverflowError("getnameinfo(): flowinfo must be 0-1048575.")
    if scope_id < 0 or scope_id > 0xFFFFFFFF:
        raise OverflowError("getnameinfo(): scope_id must be 0-4294967295.")
    fam = AF_INET6 if n >= 3 else AF_UNSPEC
    host_b = _encode_idna(host)
    rc, res = _c.getaddrinfo(host_b, str(int(port)), fam, SOCK_DGRAM, 0, 0)
    if rc != 0:
        raise gaierror(rc, res)
    if len(res) != 1:
        raise OSError("sockaddr resolved to multiple addresses")
    raw = res[0][4]
    if n >= 3 and len(raw) >= 28:
        b = bytearray(raw)
        b[4:8] = flowinfo.to_bytes(4, "big")
        b[24:28] = scope_id.to_bytes(4, "little")
        raw = bytes(b)
    rc, out = _c.getnameinfo(raw, flags)
    if rc != 0:
        raise gaierror(rc, out)
    return out


def _pack_addr(family, address, proto=0):
    if family == AF_INET:
        if not isinstance(address, tuple) or len(address) != 2:
            raise TypeError(
                "AF_INET address must be a pair (host, port), not %s"
                % type(address).__name__)
        host, port = address[0], address[1]
        if isinstance(port, float):
            raise TypeError("'float' object cannot be interpreted as an integer")
        port = _port_number(port)
        if port < 0 or port > 0xFFFF:
            raise OverflowError("getsockaddrarg: port must be 0-65535.")
        head = bytes([AF_INET & 0xFF, (AF_INET >> 8) & 0xFF,
                      (port >> 8) & 0xFF, port & 0xFF])
        return head + _resolve_v4(host) + bytes(8)
    if family == AF_INET6:
        if not isinstance(address, tuple) or not (2 <= len(address) <= 4):
            raise TypeError("AF_INET6 address must be a tuple of length 2 to 4")
        host = address[0]
        port = address[1]
        flowinfo = address[2] if len(address) >= 3 else 0
        scope_id = address[3] if len(address) >= 4 else 0
        if isinstance(port, float) or isinstance(flowinfo, float) or isinstance(scope_id, float):
            raise TypeError("'float' object cannot be interpreted as an integer")
        port = _port_number(port)
        flowinfo = int(flowinfo)
        scope_id = int(scope_id)
        if port < 0 or port > 0xFFFF:
            raise OverflowError("getsockaddrarg: port must be 0-65535.")
        if flowinfo < 0 or flowinfo > 0xFFFFF:
            raise OverflowError("getsockaddrarg: flowinfo must be 0-1048575.")
        if scope_id < 0 or scope_id > 0xFFFFFFFF:
            raise OverflowError("getsockaddrarg: scope_id must be 0-4294967295.")
        packed, scope_id = _resolve_v6(host, scope_id)
        return (AF_INET6.to_bytes(2, "little")
                + port.to_bytes(2, "big")
                + flowinfo.to_bytes(4, "big")
                + packed
                + scope_id.to_bytes(4, "little"))
    if family == AF_UNIX:
        if isinstance(address, str):
            path = address.encode("utf-8", "surrogateescape")
        else:
            path = bytes(address)
        # Empty path is Linux abstract-namespace autobind (family header only).
        if not path:
            return bytes([AF_UNIX & 0xFF, 0])
        # A filesystem path is NUL-terminated; an ABSTRACT name -- one that
        # begins with a NUL -- is not, and its length is what delimits it, so
        # a terminator there would make it a different name.
        if path[:1] != b"\x00":
            path = path + bytes(1)
        return bytes([AF_UNIX & 0xFF, 0]) + path
    if family == AF_CAN:
        if not isinstance(address, tuple) or len(address) < 1:
            raise TypeError("AF_CAN address must be a tuple")
        ifname = address[0]
        if isinstance(ifname, str):
            ifname_b = ifname.encode("utf-8")
        elif isinstance(ifname, (bytes, bytearray)):
            ifname_b = bytes(ifname)
        else:
            raise TypeError("CAN interface name must be str or bytes")
        if len(ifname_b) >= 16:
            raise OSError("interface name too long")
        if not ifname_b:
            ifindex = 0
        else:
            try:
                ifindex = _c.if_nametoindex(ifname_b)
            except OSError:
                raise OSError(19, _strerror(19)) from None
        hdr = AF_CAN.to_bytes(2, "little") + bytes(2) + ifindex.to_bytes(4, "little", signed=True)
        if proto == CAN_ISOTP:
            if len(address) != 3:
                raise TypeError("CAN_ISOTP address must be (ifname, rx_id, tx_id)")
            rx_id = _index_int(address[1])
            tx_id = _index_int(address[2])
            return hdr + rx_id.to_bytes(4, "little") + tx_id.to_bytes(4, "little") + bytes(8)
        if proto == CAN_J1939:
            if len(address) != 4:
                raise TypeError("CAN_J1939 address must be (ifname, name, pgn, addr)")
            name = _index_int(address[1])
            pgn = _index_int(address[2])
            addr = _index_int(address[3])
            return (hdr + name.to_bytes(8, "little") + pgn.to_bytes(4, "little")
                    + addr.to_bytes(1, "little") + bytes(3))
        if len(address) != 1:
            raise TypeError("AF_CAN address must be a 1-tuple (ifname,)")
        return hdr + bytes(16)
    if family == AF_ALG:
        if not isinstance(address, tuple) or not (2 <= len(address) <= 4):
            raise TypeError("AF_ALG address must be a tuple of length 2 to 4")
        alg_type = address[0]
        alg_name = address[1]
        feat = _index_int(address[2]) if len(address) >= 3 else 0
        mask = _index_int(address[3]) if len(address) >= 4 else 0
        if not isinstance(alg_type, str) or not isinstance(alg_name, str):
            raise TypeError("AF_ALG type and name must be str")
        tb = alg_type.encode("utf-8")
        nb = alg_name.encode("utf-8")
        if len(tb) >= 14:
            raise ValueError("AF_ALG type too long")
        if len(nb) >= 64:
            raise ValueError("AF_ALG name too long")
        return (AF_ALG.to_bytes(2, "little")
                + tb + bytes(14 - len(tb))
                + feat.to_bytes(4, "little")
                + mask.to_bytes(4, "little")
                + nb + bytes(64 - len(nb)))
    if family == AF_QIPCRTR:
        if not isinstance(address, tuple) or len(address) != 2:
            raise TypeError("AF_QIPCRTR address must be a 2-tuple (node, port)")
        node = _index_int(address[0])
        port = _index_int(address[1])
        return (AF_QIPCRTR.to_bytes(2, "little") + bytes(2)
                + (node & 0xFFFFFFFF).to_bytes(4, "little")
                + (port & 0xFFFFFFFF).to_bytes(4, "little"))
    raise OSError("unsupported address family %r" % (family,))


def _unpack_addr(raw, proto=0):
    if len(raw) < 2:
        return ""
    family = raw[0] | (raw[1] << 8)
    if family == AF_INET and len(raw) >= 8:
        port = (raw[2] << 8) | raw[3]
        return (inet_ntoa(raw[4:8]), port)
    if family == AF_INET6 and len(raw) >= 28:
        port = (raw[2] << 8) | raw[3]
        flowinfo = (raw[4] << 24) | (raw[5] << 16) | (raw[6] << 8) | raw[7]
        host = _c.inet_ntop(AF_INET6, raw[8:24])
        scope_id = raw[24] | (raw[25] << 8) | (raw[26] << 16) | (raw[27] << 24)
        return (host, port, flowinfo, scope_id)
    if family == AF_UNIX:
        path = raw[2:]
        if path[:1] == b"\x00":
            return bytes(path)
        i = 0
        while i < len(path) and path[i] != 0:
            i += 1
        return path[:i].decode("utf-8", "surrogateescape")
    if family == AF_CAN and len(raw) >= 8:
        ifindex = int.from_bytes(raw[4:8], "little", signed=True)
        ifname = "" if ifindex == 0 else _c.if_indextoname(ifindex)
        if proto == CAN_ISOTP and len(raw) >= 16:
            rx_id = int.from_bytes(raw[8:12], "little")
            tx_id = int.from_bytes(raw[12:16], "little")
            return (ifname, rx_id, tx_id)
        if proto == CAN_J1939 and len(raw) >= 21:
            name = int.from_bytes(raw[8:16], "little")
            pgn = int.from_bytes(raw[16:20], "little")
            addr = raw[20]
            return (ifname, name, pgn, addr)
        return (ifname,)
    if family == AF_ALG and len(raw) >= 88:
        tb = raw[2:16].split(b"\x00", 1)[0].decode("utf-8", "surrogateescape")
        feat = int.from_bytes(raw[16:20], "little")
        mask = int.from_bytes(raw[20:24], "little")
        nb = raw[24:88].split(b"\x00", 1)[0].decode("utf-8", "surrogateescape")
        return (tb, nb, feat, mask)
    if family == AF_QIPCRTR and len(raw) >= 12:
        node = int.from_bytes(raw[4:8], "little")
        port = int.from_bytes(raw[8:12], "little")
        return (node, port)
    return (family, bytes(raw[2:]))


# -------------------------------------------------------------------- socket

_UNSET = object()


class _SocketMeta(type):
    def __setattr__(cls, name, value):
        if cls is socket:
            raise TypeError(
                "cannot set '%s' attribute of immutable type 'socket'" % name)
        super().__setattr__(name, value)

    def __delattr__(cls, name):
        if cls is socket:
            raise TypeError(
                "cannot delete '%s' attribute of immutable type 'socket'" % name)
        super().__delattr__(name)


class socket(metaclass=_SocketMeta):
    """The socket object CPython implements in C.

    A descriptor, the three numbers it was made with, and a timeout.  The
    timeout is not a socket option: like CPython's, it is a non-blocking
    descriptor plus a poll() before each operation that would have waited.
    """
    __slots__ = ("_fd", "_family", "_type", "_proto", "_timeout", "_close_gate")

    def __init__(self, family=-1, type=-1, proto=-1, fileno=None):
        self._fd = -1
        self._close_gate = []
        if fileno is None:
            if family == -1:
                family = AF_INET
            if type == -1:
                type = SOCK_STREAM
            if proto == -1:
                proto = 0
            family = _c_int(family)
            type = _c_int(type)
            proto = _c_int(proto)
            self._fd = -1
            self._family = family
            self._type = type & ~(SOCK_NONBLOCK | SOCK_CLOEXEC)
            self._proto = proto
            self._timeout = None
            import sys as _sys_audit
            _sys_audit.audit("socket.__new__", self, family, type, proto)
            nonblock = bool(type & SOCK_NONBLOCK)
            # SOCK_CLOEXEC, as CPython does: a descriptor Python opens is
            # non-inheritable by default (PEP 446), so it does not survive
            # into a child process.  The bit is not part of .type.
            fd = _c.socket(family, type | SOCK_CLOEXEC, proto)
            self._fd = fd
            self._close_gate = [fd]
            self._timeout = 0.0 if nonblock else None
            if not nonblock and _GLOBAL_DEFAULT_TIMEOUT is not None:
                self.settimeout(_GLOBAL_DEFAULT_TIMEOUT)
        else:
            fd = _c_long(fileno)
            fd = ((fd + 0x80000000) & 0xFFFFFFFF) - 0x80000000
            if fd < 0:
                raise ValueError("negative file descriptor")
            self._family = _c_int(family) if family != -1 else -1
            self._type = _c_int(type) if type != -1 else -1
            self._proto = _c_int(proto) if proto != -1 else -1
            self._timeout = None
            import sys as _sys_audit
            _sys_audit.audit("socket.__new__", self, self._family, self._type, self._proto)
            # Validate fd is an open socket and auto-detect family/type/proto if -1
            raw_type = _c.getsockopt(fd, SOL_SOCKET, SO_TYPE, 4)
            det_type = raw_type[0] | (raw_type[1] << 8) | (raw_type[2] << 16) | (raw_type[3] << 24)
            if family == -1:
                raw_dom = _c.getsockopt(fd, SOL_SOCKET, SO_DOMAIN, 4)
                family = raw_dom[0] | (raw_dom[1] << 8) | (raw_dom[2] << 16) | (raw_dom[3] << 24)
            else:
                family = _c_int(family)
            if type == -1:
                type = det_type
            else:
                type = _c_int(type)
            if proto == -1:
                raw_pr = _c.getsockopt(fd, SOL_SOCKET, SO_PROTOCOL, 4)
                proto = raw_pr[0] | (raw_pr[1] << 8) | (raw_pr[2] << 16) | (raw_pr[3] << 24)
            else:
                proto = _c_int(proto)
            self._fd = fd
            self._close_gate = [fd]
            self._family = family
            self._type = type & ~(SOCK_NONBLOCK | SOCK_CLOEXEC)
            self._proto = proto
            self._timeout = None if _c.get_blocking(fd) else 0.0
            if self._timeout is None and _GLOBAL_DEFAULT_TIMEOUT is not None:
                self.settimeout(_GLOBAL_DEFAULT_TIMEOUT)

    # --- identity

    def fileno(self):
        return self._fd

    def detach(self):
        self._fd = -1
        gate = getattr(self, "_close_gate", None)
        if gate is None:
            return -1
        try:
            return gate.pop()
        except IndexError:
            return -1

    def close(self):
        self._fd = -1
        gate = getattr(self, "_close_gate", None)
        if gate is None:
            return
        try:
            fd = gate.pop()
        except IndexError:
            return
        if fd != -1:
            _c.close(fd)

    def __del__(self):
        if getattr(self, "_fd", -1) != -1:
            try:
                import warnings
                warnings.warn("unclosed %r" % (self,), ResourceWarning,
                              stacklevel=2, source=self)
            except Warning:
                raise
            except Exception:
                pass
            finally:
                self.close()

    def __repr__(self):
        return ("<socket object, fd=%d, family=%d, type=%d, proto=%d>"
                % (self._fd, self._family, self._type, self._proto))

    @property
    def family(self):
        return self._family

    @property
    def type(self):
        return self._type

    @property
    def proto(self):
        return self._proto

    @property
    def timeout(self):
        return self._timeout

    def _check(self):
        if self._fd == -1:
            raise OSError(_EBADF, "Bad file descriptor")
        return self._fd

    # --- blocking mode

    def gettimeout(self):
        return self._timeout

    def getblocking(self):
        # Blocking is "not zero", not "no timeout": a socket with a timeout
        # blocks, it just gives up eventually.  CPython documents this as
        # equivalent to gettimeout() != 0.
        return self._timeout != 0

    def setblocking(self, flag):
        self.settimeout(None if flag else 0.0)

    def settimeout(self, value):
        value = _as_timeout(value)
        if value is None:
            self._timeout = None
            _c.set_blocking(self._check(), True)
            return
        self._timeout = value
        _c.set_blocking(self._check(), False)

    def _wait(self, writing):
        """Wait out one timeout, or raise it."""
        if self._timeout is None or self._timeout == 0:
            return False
        events = _c.POLLOUT if writing else _c.POLLIN
        rem = self._timeout * 1000.0
        if rem > 0x7FFFFFFF:
            ms = 0x7FFFFFFF
        else:
            ms = int(rem)
            if ms <= 0:
                ms = 1
        got = _c.poll([self._fd, events], ms)
        if not got or got[0] == 0:
            raise timeout("timed out")
        return True

    def _io(self, writing, fn, *args):
        while True:
            try:
                return fn(self._check(), *args)
            except BlockingIOError:
                if not self._wait(writing):
                    raise

    # --- setup

    def bind(self, address):
        import sys as _sys_audit
        _sys_audit.audit("socket.bind", self, address)
        _c.bind(self._check(), _pack_addr(self._family, address, self._proto))

    def listen(self, backlog=None):
        if backlog is None:
            backlog = SOMAXCONN
        else:
            backlog = _index_int(backlog)
            if backlog < -0x80000000 or backlog > 0x7FFFFFFF:
                raise OverflowError("Python int too large to convert to C int")
        _c.listen(self._check(), backlog)

    def connect(self, address):
        import sys as _sys_audit
        _sys_audit.audit("socket.connect", self, address)
        raw = _pack_addr(self._family, address, self._proto)
        try:
            _c.connect(self._check(), raw)
        except BlockingIOError:
            # A non-blocking connect reports EINPROGRESS and finishes later.
            if self._timeout is None or self._timeout == 0:
                raise
            self._wait(True)
            err = self._error()
            if err:
                raise OSError(err, _strerror(err))
        return None

    def connect_ex(self, address):
        err = _c.connect_ex(self._check(), _pack_addr(self._family, address, self._proto))
        if err == _EINPROGRESS and self._timeout is not None and self._timeout != 0:
            try:
                self._wait(True)
            except TimeoutError:
                return _EAGAIN
            err = self._error()
        return err

    def _error(self):
        raw = _c.getsockopt(self._check(), SOL_SOCKET, SO_ERROR, 4)
        return raw[0] | (raw[1] << 8) | (raw[2] << 16) | (raw[3] << 24)

    def _accept(self):
        if self._family == AF_ALG:
            fd, _ = self._io(False, _c.accept, True)
            return fd, None
        fd, raw = self._io(False, _c.accept)
        return fd, _unpack_addr(raw, self._proto)

    def shutdown(self, how):
        how = _index_int(how)
        if how < -0x80000000 or how > 0x7FFFFFFF:
            raise OverflowError("Python int too large to convert to C int")
        _c.shutdown(self._check(), how)

    def dup(self):
        return socket(self._family, self._type, self._proto,
                      fileno=dup(self._check()))

    # --- names and options

    def getsockname(self):
        return _unpack_addr(_c.getsockname(self._check()), self._proto)

    def getpeername(self):
        return _unpack_addr(_c.getpeername(self._check()), self._proto)

    def setsockopt(self, level, optname, value, optlen=None):
        if optlen is not None:
            # setsockopt(level, optname, None, optlen) -- the zero-filled form
            value = bytes(optlen)
        elif isinstance(value, int):
            value = bytes([value & 0xFF, (value >> 8) & 0xFF,
                           (value >> 16) & 0xFF, (value >> 24) & 0xFF])
        _c.setsockopt(self._check(), level, optname, value)

    def getsockopt(self, level, optname, buflen=None):
        if buflen is None:
            raw = _c.getsockopt(self._check(), level, optname, 4)
            return (raw[0] | (raw[1] << 8) | (raw[2] << 16) | (raw[3] << 24))
        return _c.getsockopt(self._check(), level, optname, buflen)

    # --- transfer

    def send(self, data, flags=0):
        return self._io(True, _c.send, data, flags)

    def sendall(self, data, flags=0):
        view = memoryview(data)
        while len(view):
            n = self.send(view, flags)
            view = view[n:]
        return None

    def sendto(self, *args):
        n = len(args)
        if n < 2 or n > 3:
            raise TypeError("sendto() takes 2 or 3 arguments (%d given)" % n)
        data = args[0]
        try:
            memoryview(data)
        except TypeError:
            raise TypeError(
                "a bytes-like object is required, not '%s'" % type(data).__name__
            ) from None
        if n == 2:
            flags, address = 0, args[1]
        else:
            flags, address = _index_int(args[1]), args[2]
        import sys as _sys_audit
        _sys_audit.audit("socket.sendto", self, address)
        raw = _pack_addr(self._family, address, self._proto)
        return self._io(True, _c.send, data, flags, raw)

    def sendmsg(self, buffers, ancdata=(), flags=0, address=None):
        import sys as _sys_audit
        _sys_audit.audit("socket.sendmsg", self, address)
        bufs = list(buffers)
        control = None
        if ancdata:
            parts = []
            for item in ancdata:
                if not isinstance(item, (tuple, list)) or len(item) != 3:
                    raise TypeError(
                        "sendmsg() argument 2 must be an iterable of 3-tuples")
                cmsg_level, cmsg_type, cmsg_data = item
                if isinstance(cmsg_level, float) or isinstance(cmsg_type, float):
                    raise TypeError("an integer is required")
                cmsg_level = int(cmsg_level)
                cmsg_type = int(cmsg_type)
                data = memoryview(cmsg_data).tobytes()
                cmsg_len = CMSG_LEN(len(data))
                pad = CMSG_SPACE(len(data)) - cmsg_len
                hdr = (cmsg_len.to_bytes(8, "little")
                       + cmsg_level.to_bytes(4, "little", signed=True)
                       + cmsg_type.to_bytes(4, "little", signed=True))
                parts.append(hdr + data + bytes(pad))
            control = b"".join(parts)
        raw_addr = None if address is None else _pack_addr(self._family, address, self._proto)
        return self._io(True, _c.sendmsg, bufs, control, flags, raw_addr)

    def sendmsg_afalg(self, msg=None, *, op=_UNSET, iv=_UNSET, assoclen=_UNSET, flags=0):
        if op is _UNSET or op is None:
            raise TypeError("sendmsg_afalg() missing required argument 'op'")
        op = _index_int(op)
        if msg is None:
            bufs = []
        else:
            bufs = list(msg)
        ancdata = [(SOL_ALG, ALG_SET_OP, op.to_bytes(4, "little"))]
        if iv is not _UNSET:
            if iv is None:
                raise TypeError("iv must be a bytes-like object")
            iv_bytes = memoryview(iv).tobytes()
            ancdata.append((SOL_ALG, ALG_SET_IV, len(iv_bytes).to_bytes(4, "little") + iv_bytes))
        if assoclen is not _UNSET:
            if assoclen is None or isinstance(assoclen, float):
                raise TypeError("assoclen must be a non-negative integer")
            assoclen = _index_int(assoclen)
            if assoclen < 0 or assoclen > 0xFFFFFFFF:
                raise TypeError("assoclen must be a non-negative integer")
            ancdata.append((SOL_ALG, ALG_SET_AEAD_ASSOCLEN, assoclen.to_bytes(4, "little")))
        flags = _index_int(flags)
        return self.sendmsg(bufs, ancdata, flags)

    def recv(self, bufsize, flags=0):
        return self._io(False, _c.recv, bufsize, flags)

    def recv_into(self, buffer, nbytes=0, flags=0):
        with memoryview(buffer) as view:
            return self._io(False, _c.recv_into, view, nbytes, flags)

    def recvfrom(self, bufsize, flags=0):
        data, raw = self._io(False, _c.recvfrom, bufsize, flags)
        return data, _unpack_addr(raw, self._proto)

    def recvfrom_into(self, buffer, nbytes=0, flags=0):
        with memoryview(buffer) as mv:
            with mv.cast("B") as view:
                buflen = len(view)
                nbytes = _index_int(nbytes)
                if nbytes < 0:
                    raise ValueError("negative buffersize in recvfrom_into")
                if nbytes == 0:
                    nbytes = buflen
                elif nbytes > buflen:
                    raise ValueError("nbytes is greater than the length of the buffer")
                data, addr = self.recvfrom(nbytes, flags)
                view[:len(data)] = data
                return len(data), addr

    def recvmsg(self, bufsize, ancbufsize=0, flags=0):
        if isinstance(bufsize, float):
            raise TypeError("'float' object cannot be interpreted as an integer")
        bufsize = int(bufsize)
        if bufsize < 0:
            raise ValueError("negative buffer size in recvmsg")
        if isinstance(ancbufsize, float):
            raise TypeError("'float' object cannot be interpreted as an integer")
        ancbufsize = int(ancbufsize)
        if ancbufsize < 0:
            raise ValueError("invalid ancillary data buffer length")
        buf = bytearray(bufsize)
        n, ctrl, rflags, raw_addr = self._io(
            False, _c.recvmsg, [buf], ancbufsize, flags)
        ancdata = _parse_ancdata(ctrl, rflags)
        addr = None if not raw_addr else _unpack_addr(raw_addr, self._proto)
        return (bytes(buf[:n]), ancdata, rflags, addr)

    def recvmsg_into(self, buffers, ancbufsize=0, flags=0):
        bufs = list(buffers)
        if isinstance(ancbufsize, float):
            raise TypeError("'float' object cannot be interpreted as an integer")
        ancbufsize = int(ancbufsize)
        if ancbufsize < 0:
            raise ValueError("invalid ancillary data buffer length")
        n, ctrl, rflags, raw_addr = self._io(
            False, _c.recvmsg, bufs, ancbufsize, flags)
        ancdata = _parse_ancdata(ctrl, rflags)
        addr = None if not raw_addr else _unpack_addr(raw_addr, self._proto)
        return (n, ancdata, rflags, addr)


def _parse_ancdata(ctrl, rflags):
    ancdata = []
    clen = len(ctrl)
    off = 0
    while off + 16 <= clen:
        cmsg_len = int.from_bytes(ctrl[off:off + 8], "little")
        cmsg_level = int.from_bytes(ctrl[off + 8:off + 12], "little", signed=True)
        cmsg_type = int.from_bytes(ctrl[off + 12:off + 16], "little", signed=True)
        if cmsg_len < 16:
            break
        end = off + cmsg_len
        if end > clen:
            if rflags & MSG_CTRUNC:
                ancdata.append((cmsg_level, cmsg_type, bytes(ctrl[off + 16:])))
            break
        ancdata.append((cmsg_level, cmsg_type, bytes(ctrl[off + 16:end])))
        step = (cmsg_len + 7) & ~7
        if step < 16:
            break
        off += step
    return ancdata


SocketType = socket


def socketpair(family=AF_UNIX, type=SOCK_STREAM, proto=0):
    a, b = _c.socketpair(family, type | SOCK_CLOEXEC, proto)
    return (socket(family, type, proto, fileno=a),
            socket(family, type, proto, fileno=b))


try:
    from errno import EBADF as _EBADF, EAGAIN as _EAGAIN, EINPROGRESS as _EINPROGRESS
except ImportError:
    _EBADF, _EAGAIN, _EINPROGRESS = 9, 11, 115


def _strerror(err):
    try:
        import os
        return os.strerror(err)
    except Exception:
        return "error %d" % err


def CMSG_LEN(length):
    if isinstance(length, float):
        raise TypeError("'float' object cannot be interpreted as an integer")
    length = int(length)
    if length < 0 or length > 0x7FFFFFFF - 16:
        raise OverflowError("CMSG_LEN() argument out of range")
    return 16 + length


def CMSG_SPACE(length):
    if isinstance(length, float):
        raise TypeError("'float' object cannot be interpreted as an integer")
    length = int(length)
    if length < 0 or length > 0x7FFFFFFF - 24:
        raise OverflowError("CMSG_SPACE() argument out of range")
    space = 16 + ((length + 7) & ~7)
    if space > 0x7FFFFFFF:
        raise OverflowError("CMSG_SPACE() argument out of range")
    return space


__all__ = ["socket", "socketpair", "SocketType", "error", "timeout",
           "gaierror", "herror", "has_ipv6", "BDADDR_ANY", "BDADDR_LOCAL",
           "getdefaulttimeout", "setdefaulttimeout", "gethostname", "sethostname",
           "gethostbyname", "gethostbyname_ex", "gethostbyaddr",
           "getaddrinfo", "getnameinfo", "getservbyname",
           "getservbyport", "getprotobyname", "dup", "close",
           "inet_aton", "inet_ntoa", "inet_pton", "inet_ntop",
           "if_nameindex", "if_nametoindex", "if_indextoname",
           "htons", "htonl", "ntohs", "ntohl",
           "CMSG_LEN", "CMSG_SPACE"]
__all__.extend([_n for _n in dir(_c) if (_n.isupper() or _n == "AF_DECnet") and _n in globals()])

import _impcore
_impcore._as_builtins(globals())
del _impcore
