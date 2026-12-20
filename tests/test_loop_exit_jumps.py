# A loop whose exit falls on the function's implicit return, inside other blocks.
import asyncio


class It:
    def __init__(self, n):
        self.i, self.n = 0, n

    def __aiter__(self):
        return self

    async def __anext__(self):
        if self.i == self.n:
            raise StopAsyncIteration
        self.i += 1
        return self.i


async def in_while(h, z, log):
    if h:
        while z:
            z -= 1
            async for x in It(2):
                log.append((z, x))


async def in_try(h, z, log):
    while z:
        z -= 1
        try:
            async for x in It(2):
                if x == 2:
                    continue
                log.append((z, x))
        finally:
            log.append("f")


async def comp(h, z, log):
    if h:
        while z:
            z -= 1
            log.append([x async for x in It(z)])


async def in_else(h, z, log):
    if h:
        log.append("h")
    else:
        while z:
            z -= 1
            async for x in It(1):
                pass
            else:
                log.append("else")


for f in (in_while, in_try, comp, in_else):
    for h in (0, 1):
        log = []
        print(f.__name__, h, asyncio.run(f(h, 2, log)), log)
