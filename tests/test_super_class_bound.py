"""Verify class-bound super(C, cls).attr() does not bind plain functions."""

import enum


class Base:
    pass


def plain_fn(cls, x):
    return (cls.__name__, x)


# Assign a plain function directly into Base.__dict__ (not wrapped in staticmethod),
# just as EnumType does for IntEnum.__new__ = Enum.__new__.
Base.plain = plain_fn


class Sub(Base):
    @classmethod
    def call_via_super(cls, x):
        return super().plain(cls, x)


print("plain:", Sub.call_via_super(42))


class BadSuper(enum.IntEnum):
    def __new__(cls, value):
        return super().__new__(cls, value)


try:
    class BadSuperMember(enum.IntEnum):
        def __new__(cls, value):
            return super().__new__(cls, value)
        failed = 1
except TypeError as e:
    print("enum err:", "has no members defined" in str(e))
