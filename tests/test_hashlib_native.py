"""The _hashlib module itself: every function, the three types, what each says
to a wrong argument, its docstrings and signatures, and one object used from
several threads."""
import copy
import hashlib
import pickle
import re
import threading

import _hashlib as h


def t(f,*a,**k):
    try: r=f(*a,**k); r=r if not isinstance(r,(bytes,str)) or len(r)<90 else len(r)
    except BaseException as e: r=type(e).__name__+": "+str(e)
    print(re.sub("0x[0-9a-f]+", "ADDR", repr(r))[:170])
s=h.new("shake_128",b"x")
for n in (-1,0,5,300,1<<61,(1<<64)-10,1<<64,"a",None): t(s.digest,n); t(s.hexdigest,n)
t(s.digest); t(s.digest,length=3); t(s.digest,1,2); t(s.hexdigest)
m=h.new("md5"); t(m.update); t(m.update,"a"); t(m.update,5); t(m.update,1,2); t(m.digest,1); t(m.copy,1);t(m.hexdigest,1)
t(h.new); t(h.new,5); t(h.new,"nope"); t(h.new,"md5","x"); t(h.new,"md5",None); t(h.new,"a\0b"); t(h.new,"md5",b"",True); t(h.new,"md5",name="x"); t(h.new,"md5",foo=1)
t(h.openssl_md5,1); t(h.openssl_md5,b"",1); t(h.openssl_md5,string=b"a"); t(h.openssl_md5,data=b"a")
t(h.HASH); t(h.HMAC); t(h.HASHXOF,"a"); t(type,"X",(h.HMAC,),{}); X=type("X",(h.HASH,),{}); t(X)
for a in ((),(1,),("md5",),("md5",b"a",b"b",1),("md5","a",b"b",1),("md5",b"a",b"b",0),("md5",b"a",b"b",1<<31),("md5",b"a",b"b",1<<70),("md5",b"a",b"b",1.5),("md5",b"a",b"b",1,0),("md5",b"a",b"b",1,1<<31),("md5",b"a",b"b",1,1<<70),("md5",b"a",b"b",1,"a"),("zz",b"a",b"b",1),("md5",b"a",b"b",1,4),("md5",b"a",b"b",1,None,3),(b"md5",b"a",b"b",1),("a\0",b"a",b"b",1),("md5",5,b"b",1),("shake_128",b"a",b"b",1)): t(h.pbkdf2_hmac,*a)
K=dict(salt=b"s",n=2,r=8,p=1)
t(h.scrypt); t(h.scrypt,b"p"); t(h.scrypt,b"p",b"s")
for k in (K,{**K,"n":3},{**K,"n":1},{**K,"n":None},{**K,"n":-2},{**K,"n":1.0},{**K,"r":-1},{**K,"r":0},{**K,"p":-1},{**K,"p":0},{**K,"maxmem":-1},{**K,"maxmem":1<<31},{**K,"maxmem":1},{**K,"dklen":0},{**K,"dklen":1<<31},{**K,"salt":None},{**K,"salt":"a"},{**K,"dklen":"a"},{"n":2,"r":1,"p":1},{"salt":b"a","r":1,"p":1},{"salt":b"a","n":2,"p":1},{"salt":b"a","n":2,"r":1},{**K,"n":1<<70}): t(h.scrypt,b"p",**k)
t(h.hmac_digest); t(h.hmac_digest,b"k",b"m","md5"); t(h.hmac_digest,b"k",b"m","zz"); t(h.hmac_digest,b"k",b"m",len); t(h.hmac_digest,b"k",b"m",h.openssl_md5); t(h.hmac_digest,b"k",b"m",None);t(h.hmac_digest,b"k",b"m",[]);t(h.hmac_digest,"k",b"m",1);t(h.hmac_digest,b"k",5,"md5"); t(h.hmac_digest,b"k",b"m","shake_128")
t(h.hmac_new); t(h.hmac_new,b"k"); t(h.hmac_new,b"k",b"m"); t(h.hmac_new,b"k",b"m",None); t(h.hmac_new,b"k",5,"md5"); t(h.hmac_new,b"k","a","md5"); t(h.hmac_new,"k"); t(h.hmac_new,b"k",None,"zz"); t(h.hmac_new,b"k",digestmod=h.openssl_sha1,msg=b"a"); t(h.hmac_new,b"",b"","shake_128")
m=h.hmac_new(b"k",b"m","sha3_256"); print(m.name,m.digest_size,m.block_size,m.hexdigest(),m.digest()==m.copy().digest()); t(m.update,msg=b"a"); t(m.update); t(m.update,"a"); t(m.update,None); t(m.digest,1); t(setattr,m,"name",1); t(setattr,h.HMAC,"x",1); t(setattr,m,"x",1)
t(h.compare_digest,"a","a"); t(h.compare_digest,"a","\xe9"); t(h.compare_digest,"a",b"a"); t(h.compare_digest,1,2); t(h.compare_digest,b"a",memoryview(b"a")); t(h.compare_digest,b"a"); t(h.get_fips_mode); t(h.get_fips_mode,1)
for T in (h.HASH,h.HASHXOF,h.HMAC): print(T,T.__mro__,T.__module__,T.__name__,sorted(k for k in T.__dict__),[(k,type(v).__name__,getattr(v,"__text_signature__",0),getattr(v,"__doc__",0)) for k,v in sorted(T.__dict__.items())])
print(sorted(k for k in h.__dict__ if k not in("__loader__","__spec__","__file__")),h.__doc__)
for k,v in sorted(h.__dict__.items()):
    if callable(v) and not isinstance(v,type) and k!="__loader__": print(k,type(v).__name__,v.__text_signature__,repr(v.__doc__),v.__module__,v.__qualname__)
print(re.sub("0x[0-9a-f]+","ADDR",str(h._constructors))); print(type(h.openssl_md_meth_names),{"md5","sha256","shake_128"}<h.openssl_md_meth_names); print(h.UnsupportedDigestmodError.__mro__,h.UnsupportedDigestmodError.__module__,h.UnsupportedDigestmodError.__doc__)
for n in sorted(hashlib.algorithms_guaranteed):
    x=h.new(n,b"abc"); print(n,type(x).__name__,x.name,x.digest_size,x.block_size, x.hexdigest(4) if x.digest_size==0 else x.hexdigest()); print(repr(x).split(" at ")[0].split(" @ ")[0])
t(pickle.dumps,m); t(copy.copy,m); t(pickle.loads,pickle.dumps(h.openssl_md5))

# One object, several threads, buffers on both sides of the size at which the
# interpreter is let go: the count is right whatever the order.
for new in (h.openssl_sha256, lambda: h.hmac_new(b"k", digestmod="sha256")):
    x = new()
    def feed(size):
        for _ in range(50):
            x.update(b"z" * size)
            x.copy().digest()
    threads = [threading.Thread(target=feed, args=(n,)) for n in (1, 100, 5000, 70000)]
    for th in threads: th.start()
    for th in threads: th.join()
    y = new(); y.update(b"z" * 50 * 75101)
    print(x.hexdigest() == y.hexdigest())
big = bytearray(b"q" * 100000)
print(h.openssl_md5(big).hexdigest(), h.openssl_md5(memoryview(big)[::1]).hexdigest())
t(h.openssl_md5, memoryview(big)[::2]); t(h.openssl_md5, memoryview(bytes(16)).cast("B", (4, 4)))
big.clear()
class Bad:
    def __bool__(self): raise KeyError("no")
t(h.new, "md5", usedforsecurity=Bad()); t(h.openssl_md5, b"", usedforsecurity=Bad())
