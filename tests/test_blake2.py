"""_blake2: digests of every length around a block, the parameters, and each refusal."""
import hashlib,random,_blake2,pickle,copy,threading
from hashlib import blake2b,blake2s
def t(n,f):
    try: r=f()
    except Exception as e: r=(type(e).__name__,str(e))
    print(n,r)
random.seed(5)
acc=hashlib.sha256()
for c in (blake2b,blake2s):
    for n in list(range(0,300))+[1000,2047,2048,5000]:
        d=random.randbytes(n); acc.update(c(d).digest())
        h=c(); i=0
        while i<n:
            k=random.choice([1,3,63,64,65,127,128,129,500]); h.update(d[i:i+k]); i+=k
            if k==3: h.digest()
            h=h.copy()
        assert h.digest()==c(d).digest(),(c,n)
        assert h.hexdigest()==h.digest().hex()
    M=c.MAX_DIGEST_SIZE
    for _ in range(500):
        k=dict(digest_size=random.randint(1,M),key=random.randbytes(random.randint(0,c.MAX_KEY_SIZE)),salt=random.randbytes(random.randint(0,c.SALT_SIZE)),person=random.randbytes(random.randint(0,c.PERSON_SIZE)),fanout=random.randint(0,255),depth=random.randint(1,255),leaf_size=random.randrange(2**32),node_offset=random.randrange(2**(64 if M==64 else 48)),node_depth=random.randint(0,255),inner_size=random.randint(0,M),last_node=random.random()<.5)
        h=c(random.randbytes(random.randint(0,300)),**k); acc.update(h.digest()); assert h.digest_size==k["digest_size"]==len(h.digest())
print(acc.hexdigest())
class I:
    def __index__(s): return 3
    def __bool__(s): raise ValueError("b")
for c in (blake2b,blake2s):
    for i,k in enumerate((dict(leaf_size=None),dict(leaf_size=I()),dict(leaf_size=2**64),dict(leaf_size=2**63),dict(leaf_size=2**32),dict(leaf_size=-1),dict(leaf_size=-2**70),dict(leaf_size=True),dict(node_offset=I()),dict(node_offset=-1),dict(node_offset=2**64),dict(node_offset=2**48),dict(node_offset=2**64-1),dict(digest_size=None),dict(digest_size=I()),dict(digest_size=-1),dict(digest_size=2**31),dict(digest_size=2**64),dict(digest_size=1.5),dict(key="a"),dict(key=None),dict(key=5),dict(key=b"a"*99),dict(salt=b"a"*99),dict(person=b"a"*99),dict(salt=memoryview(b"abcd")[::2]),dict(key=bytearray(b"ab"),salt=memoryview(b"cd"),person=b""),dict(last_node=[]),dict(last_node=I()),dict(usedforsecurity=I()),dict(usedforsecurity=False),dict(digest_size=0,key=b"a"*99),dict(data=b"a"),dict(string=b""),dict(fanout=-1),dict(fanout=256),dict(depth=0),dict(depth=256),dict(node_depth=-1),dict(node_depth=256),dict(inner_size=-1),dict(inner_size=99),dict(key=b"a",foo=1))): t(i,lambda:c(b"x",**k).hexdigest())
    for i,a in enumerate((("a",),("",),(5,),(None,),(0,),(memoryview(b"abcd")[::2],),(memoryview(b"abcd").cast("B",(2,2)),),(b"a",b"b"),(bytearray(b"q"),))): t(i,lambda:c(*a).hexdigest())
    h=c(b"q")
    t("u",lambda:h.update()); t("u",lambda:h.update(1)); t("u",lambda:h.update("a")); t("u",lambda:h.update(data=b"a")); t("u",lambda:h.update(memoryview(b"abcd")[::2]))
    t("d",lambda:h.digest(1)); t("d",lambda:h.hexdigest(x=1)); t("c",lambda:h.copy(1)); t("n",lambda:(h.name,h.block_size,h.digest_size)); t("r",lambda:repr(h).split(" at ")[0])
    t("set",lambda:setattr(h,"name",1)); t("set",lambda:setattr(h,"x",1)); t("set",lambda:setattr(c,"x",1))
    t("pk",lambda:pickle.dumps(h)); t("cp",lambda:copy.copy(h)); t("eq",lambda:h==h.copy()); t("w",lambda:__import__("weakref").ref(h))
    t("dict",lambda:sorted(c.__dict__)); t("doc",lambda:(c.__doc__,c.__text_signature__,c.update.__doc__,c.copy.__text_signature__,c.__module__,c.__qualname__))
    t("sub",lambda:type("X",(c,),{})); t("new",lambda:c.__new__(c,b"q").hexdigest()[:9]); t("new",lambda:c.__new__(int)); t("cls",lambda:c.update(5,b"a"))
    # One object fed by four threads: each update is whole.
    h=c(); ts=[threading.Thread(target=lambda:[h.update(b"z"*3000) for _ in range(50)]) for _ in range(4)]
    for x in ts: x.start()
    for x in ts: x.join()
    print(h.digest()==c(b"z"*600000).digest())
print(sorted(k for k in dir(_blake2) if not k.startswith("__")),ascii(_blake2.__doc__),_blake2.BLAKE2S_SALT_SIZE)
print(hashlib.new("blake2b",b"a").hexdigest()[:20],hashlib.new("blake2s",digest_size=4).hexdigest())
