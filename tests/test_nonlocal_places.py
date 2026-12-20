# Where the error for a bad `nonlocal` points, whatever block it is in.
for s in ["nonlocal a", "if x:\n nonlocal a", "with b:\n nonlocal a",
          "try: pass\nfinally:\n nonlocal q, a", "try: pass\nexcept: nonlocal a",
          "for i in b:\n pass\nelse:\n nonlocal a", "while 1:\n nonlocal a",
          "match x:\n case 1:\n  nonlocal a", "if x: pass\nelif y: pass\nelse: nonlocal b",
          "def f():\n with b:\n  nonlocal a",
          "class C:\n try: pass\n except E: pass\n else:\n  nonlocal a",
          "with a: nonlocal n; nonlocal n", "with a: pass; nonlocal n",
          "try: pass\nexcept* A:\n for i in b:\n  nonlocal a",
          "def f():\n x=1\n def g():\n  with q:\n   nonlocal zz",
          "async def f():\n async for i in j:\n  nonlocal a",
          "def f():\n with b:\n  global a\n  nonlocal a",
          "nonlocal a\nreturn", "nonlocal a\n[(i := 1) for i in x]"]:
    try:
        compile(s, "f", "exec")
        print("ok", s)
    except SyntaxError as e:
        print(e.msg, e.lineno, e.offset, e.end_lineno, e.end_offset)
