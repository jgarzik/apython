# setuptools/_distutils requires all standard compiler sysconfig variables
# (including LDCXXSHARED) to be strings rather than None so optional C
# extensions can fail cleanly and fall back to pure Python.
import sysconfig

REQUIRED_STR_VARS = (
    "CC",
    "CXX",
    "CFLAGS",
    "CCSHARED",
    "LDSHARED",
    "LDCXXSHARED",
    "SHLIB_SUFFIX",
    "AR",
    "ARFLAGS",
)

for name in REQUIRED_STR_VARS:
    val = sysconfig.get_config_var(name)
    print(name, isinstance(val, str))
