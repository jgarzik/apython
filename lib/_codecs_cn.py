"""Mainland Chinese multibyte codecs."""

from _multibytecodec import _getcodec


def getcodec(name, /):
    return _getcodec(name, ('gb2312', 'gbk', 'gb18030', 'hz'))

import _impcore
_impcore._as_builtins(globals())
del _impcore
