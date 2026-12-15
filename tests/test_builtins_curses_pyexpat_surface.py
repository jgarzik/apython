"""Verify builtins True/False/None, _curses KEY_F0..63 & __version__, and pyexpat.features."""

import builtins
import _curses
import curses
import pyexpat

print("builtins:", getattr(builtins, "True") is True,
      getattr(builtins, "False") is False,
      getattr(builtins, "None") is None)
print("in_dir:", all(k in dir(builtins) for k in ("True", "False", "None")))

print("curses_version:", _curses.__version__, _curses.__version__ == _curses.version)
print("key_f:", _curses.KEY_F0, _curses.KEY_F1, _curses.KEY_F12, _curses.KEY_F63)
print("curses_key_f:", curses.KEY_F0 == _curses.KEY_F0, curses.KEY_F63 == _curses.KEY_F63)
print("no_key_f_underscore:", not hasattr(_curses, "KEY_F_0"), not hasattr(curses, "KEY_F_0"))

feats = dict(pyexpat.features)
print("pyexpat_features_list:", isinstance(pyexpat.features, list) and len(pyexpat.features) > 0)
print("pyexpat_sizeof:", feats.get("sizeof(XML_Char)"), feats.get("sizeof(XML_LChar)"))
print("pyexpat_dtd_ns:", "XML_DTD" in feats, "XML_NS" in feats)
print("pyexpat_no_leaks:", not hasattr(pyexpat, "sys"), not hasattr(pyexpat, "types"))
