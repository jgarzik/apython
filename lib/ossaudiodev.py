"""Python interface to the Open Sound System, Linux's first audio API.

A device is a descriptor and everything done to one is an ioctl, so this is
CPython's ossaudiodev.c written over `os` and `fcntl`.  Arguments are checked
here in that file's order: a closed device before a wrong argument.
"""

import os as _os
import select as _select
from errno import EAGAIN as _EAGAIN
from _iocore import _freeze_type, _opaque_type
from fcntl import F_SETFL as _F_SETFL, fcntl as _fcntl, ioctl as _ioctl
from operator import index as _index
from struct import pack as _pack, unpack as _unpack
from warnings import warn as _warn

_warn("'ossaudiodev' is deprecated and slated for removal in Python 3.13",
      DeprecationWarning, stacklevel=2)


class OSSAudioError(Exception):
    pass


error = OSSAudioError

control_labels = [
    "Vol  ", "Bass ", "Trebl", "Synth", "Pcm  ", "Spkr ", "Line ", "Mic  ",
    "CD   ", "Mix  ", "Pcm2 ", "Rec  ", "IGain", "OGain", "Line1", "Line2",
    "Line3", "Digital1", "Digital2", "Digital3", "PhoneIn", "PhoneOut",
    "Video", "Radio", "Monitor"]
control_names = [
    "vol", "bass", "treble", "synth", "pcm", "speaker", "line", "mic", "cd",
    "mix", "pcm2", "rec", "igain", "ogain", "line1", "line2", "line3", "dig1",
    "dig2", "dig3", "phin", "phout", "video", "radio", "monitor"]

AFMT_QUERY = 0x0
AFMT_MU_LAW = 0x1
AFMT_A_LAW = 0x2
AFMT_IMA_ADPCM = 0x4
AFMT_U8 = 0x8
AFMT_S16_LE = 0x10
AFMT_S16_BE = 0x20
AFMT_S8 = 0x40
AFMT_U16_LE = 0x80
AFMT_U16_BE = 0x100
AFMT_MPEG = 0x200
AFMT_AC3 = 0x400
AFMT_S16_NE = 0x10
SOUND_MIXER_NRDEVICES = 25
SOUND_MIXER_VOLUME = 0
SOUND_MIXER_BASS = 1
SOUND_MIXER_TREBLE = 2
SOUND_MIXER_SYNTH = 3
SOUND_MIXER_PCM = 4
SOUND_MIXER_SPEAKER = 5
SOUND_MIXER_LINE = 6
SOUND_MIXER_MIC = 7
SOUND_MIXER_CD = 8
SOUND_MIXER_IMIX = 9
SOUND_MIXER_ALTPCM = 10
SOUND_MIXER_RECLEV = 11
SOUND_MIXER_IGAIN = 12
SOUND_MIXER_OGAIN = 13
SOUND_MIXER_LINE1 = 14
SOUND_MIXER_LINE2 = 15
SOUND_MIXER_LINE3 = 16
SOUND_MIXER_DIGITAL1 = 17
SOUND_MIXER_DIGITAL2 = 18
SOUND_MIXER_DIGITAL3 = 19
SOUND_MIXER_PHONEIN = 20
SOUND_MIXER_PHONEOUT = 21
SOUND_MIXER_VIDEO = 22
SOUND_MIXER_RADIO = 23
SOUND_MIXER_MONITOR = 24
SNDCTL_COPR_HALT = 0xc0144307
SNDCTL_COPR_LOAD = 0xcfb04301
SNDCTL_COPR_RCODE = 0xc0144303
SNDCTL_COPR_RCVMSG = 0x8fa44309
SNDCTL_COPR_RDATA = 0xc0144302
SNDCTL_COPR_RESET = 0x4300
SNDCTL_COPR_RUN = 0xc0144306
SNDCTL_COPR_SENDMSG = 0xcfa44308
SNDCTL_COPR_WCODE = 0x40144305
SNDCTL_COPR_WDATA = 0x40144304
SNDCTL_DSP_BIND_CHANNEL = 0xc0045041
SNDCTL_DSP_CHANNELS = 0xc0045006
SNDCTL_DSP_GETBLKSIZE = 0xc0045004
SNDCTL_DSP_GETCAPS = 0x8004500f
SNDCTL_DSP_GETCHANNELMASK = 0xc0045040
SNDCTL_DSP_GETFMTS = 0x8004500b
SNDCTL_DSP_GETIPTR = 0x800c5011
SNDCTL_DSP_GETISPACE = 0x8010500d
SNDCTL_DSP_GETODELAY = 0x80045017
SNDCTL_DSP_GETOPTR = 0x800c5012
SNDCTL_DSP_GETOSPACE = 0x8010500c
SNDCTL_DSP_GETSPDIF = 0x80045043
SNDCTL_DSP_GETTRIGGER = 0x80045010
SNDCTL_DSP_MAPINBUF = 0x80105013
SNDCTL_DSP_MAPOUTBUF = 0x80105014
SNDCTL_DSP_NONBLOCK = 0x500e
SNDCTL_DSP_POST = 0x5008
SNDCTL_DSP_PROFILE = 0x40045017
SNDCTL_DSP_RESET = 0x5000
SNDCTL_DSP_SAMPLESIZE = 0xc0045005
SNDCTL_DSP_SETDUPLEX = 0x5016
SNDCTL_DSP_SETFMT = 0xc0045005
SNDCTL_DSP_SETFRAGMENT = 0xc004500a
SNDCTL_DSP_SETSPDIF = 0x40045042
SNDCTL_DSP_SETSYNCRO = 0x5015
SNDCTL_DSP_SETTRIGGER = 0x40045010
SNDCTL_DSP_SPEED = 0xc0045002
SNDCTL_DSP_STEREO = 0xc0045003
SNDCTL_DSP_SUBDIVIDE = 0xc0045009
SNDCTL_DSP_SYNC = 0x5001
SNDCTL_FM_4OP_ENABLE = 0x4004510f
SNDCTL_FM_LOAD_INSTR = 0x40285107
SNDCTL_MIDI_INFO = 0xc074510c
SNDCTL_MIDI_MPUCMD = 0xc0216d02
SNDCTL_MIDI_MPUMODE = 0xc0046d01
SNDCTL_MIDI_PRETIME = 0xc0046d00
SNDCTL_SEQ_CTRLRATE = 0xc0045103
SNDCTL_SEQ_GETINCOUNT = 0x80045105
SNDCTL_SEQ_GETOUTCOUNT = 0x80045104
SNDCTL_SEQ_GETTIME = 0x80045113
SNDCTL_SEQ_NRMIDIS = 0x8004510b
SNDCTL_SEQ_NRSYNTHS = 0x8004510a
SNDCTL_SEQ_OUTOFBAND = 0x40085112
SNDCTL_SEQ_PANIC = 0x5111
SNDCTL_SEQ_PERCMODE = 0x40045106
SNDCTL_SEQ_RESET = 0x5100
SNDCTL_SEQ_RESETSAMPLES = 0x40045109
SNDCTL_SEQ_SYNC = 0x5101
SNDCTL_SEQ_TESTMIDI = 0x40045108
SNDCTL_SEQ_THRESHOLD = 0x4004510d
SNDCTL_SYNTH_CONTROL = 0xcfa45115
SNDCTL_SYNTH_ID = 0xc08c5114
SNDCTL_SYNTH_INFO = 0xc08c5102
SNDCTL_SYNTH_MEMAVL = 0xc004510e
SNDCTL_SYNTH_REMOVESAMPLE = 0xc00c5116
SNDCTL_TMR_CONTINUE = 0x5404
SNDCTL_TMR_METRONOME = 0x40045407
SNDCTL_TMR_SELECT = 0x40045408
SNDCTL_TMR_SOURCE = 0xc0045406
SNDCTL_TMR_START = 0x5402
SNDCTL_TMR_STOP = 0x5403
SNDCTL_TMR_TEMPO = 0xc0045405
SNDCTL_TMR_TIMEBASE = 0xc0045401

_SOUND_MIXER_READ_RECSRC = 0x80044dff
_SOUND_MIXER_READ_DEVMASK = 0x80044dfe
_SOUND_MIXER_READ_RECMASK = 0x80044dfd
_SOUND_MIXER_READ_STEREODEVS = 0x80044dfb
_SOUND_MIXER_WRITE_RECSRC = 0xc0044dff
_MIXER_READ = 0x80044d00                # | the channel
_MIXER_WRITE = 0xc0044d00


def _parse(name, args, low, high):
    """Refuse a call of `name` with the wrong number of arguments."""
    n = len(args)
    if low <= n <= high:
        return
    who = f"{name}()" if name else "function"
    bound = low if n < low else high
    how = "exactly" if low == high else "at least" if n < low else "at most"
    raise TypeError(f"{who} takes {how} {bound} argument"
                    f"{'' if bound == 1 else 's'} ({n} given)")


def _string(name, i, value):
    if not isinstance(value, str):
        kind = "None" if value is None else type(value).__name__
        who = f"{name}() " if name else ""
        raise TypeError(f"{who}argument {i} must be str, not {kind}")
    if "\0" in value:
        raise ValueError("embedded null character")
    return value


def _int(value):
    value = _index(value)
    if value > 0x7fffffff:
        raise OverflowError("signed integer is greater than maximum")
    if value < -0x80000000:
        raise OverflowError("signed integer is less than minimum")
    return value


def _ints(fd, request, *values):
    """One ioctl on a struct of C ints -> what the driver left in it."""
    layout = f"{len(values)}i"
    return _unpack(layout, _ioctl(fd, request, _pack(layout, *values)))


class _Device:
    """What the two kinds of device share: a descriptor, closed once."""

    __slots__ = ("_fd",)

    def __new__(cls, *args, **kwargs):
        raise TypeError(
            f"cannot create 'ossaudiodev.{cls.__name__}' instances")

    def _check(self):
        if self._fd < 0:
            raise ValueError("Operation on closed OSS device.")
        return self._fd

    def _set(self, name, args, request):
        fd = self._check()
        _parse(name, args, 1, 1)
        return _ints(fd, request, _int(args[0]))[0]

    def close(self):
        fd = self._fd
        if fd >= 0:
            self._fd = -1
            _os.close(fd)

    def fileno(self):
        return self._check()

    def __enter__(self):
        return self

    def __exit__(self, *args):
        self.close()

    def __del__(self):
        fd = self._fd
        if fd >= 0:
            self._fd = -1
            try:
                _os.close(fd)
            except OSError:
                pass


_MODES = {"r": _os.O_RDONLY, "w": _os.O_WRONLY, "rw": _os.O_RDWR}

# Bytes in one sample of each format that has a fixed size.
_SAMPLE_SIZE = {AFMT_MU_LAW: 1, AFMT_A_LAW: 1, AFMT_U8: 1, AFMT_S8: 1,
                AFMT_S16_LE: 2, AFMT_S16_BE: 2, AFMT_U16_LE: 2, AFMT_U16_BE: 2}


@_opaque_type
class oss_audio_device(_Device):
    __slots__ = ("_name", "_mode")

    name = property(lambda self: self._name)
    mode = property(lambda self: self._mode)
    closed = property(lambda self: self._fd == -1)

    def _command(self, name, args, request):
        fd = self._check()
        _parse(name, args, 0, 0)
        _ioctl(fd, request, 0)

    def read(self, *args):
        fd = self._check()
        _parse("read", args, 1, 1)
        size = _index(args[0])
        if size < 0:
            raise SystemError(
                "Negative size passed to PyBytes_FromStringAndSize")
        return _os.read(fd, size)

    def write(self, *args):
        fd = self._check()
        _parse("write", args, 1, 1)
        return _os.write(fd, args[0])

    def writeall(self, *args):
        fd = self._check()
        _parse("writeall", args, 1, 1)
        with memoryview(args[0]) as data, data.cast("B") as rest:
            done = 0
            while done < len(rest):
                _select.select([], [fd], [])
                try:
                    done += _os.write(fd, rest[done:done + 0x7fffffff])
                except OSError as e:
                    if e.errno != _EAGAIN:
                        raise

    def nonblock(self):
        _ioctl(self._check(), SNDCTL_DSP_NONBLOCK, 0)

    def setfmt(self, *args):
        return self._set("setfmt", args, SNDCTL_DSP_SETFMT)

    def getfmts(self):
        return _ints(self._check(), SNDCTL_DSP_GETFMTS, 0)[0]

    def channels(self, *args):
        return self._set("channels", args, SNDCTL_DSP_CHANNELS)

    def speed(self, *args):
        return self._set("speed", args, SNDCTL_DSP_SPEED)

    def sync(self, *args):
        self._command("sync", args, SNDCTL_DSP_SYNC)

    flush = sync

    def reset(self, *args):
        self._command("reset", args, SNDCTL_DSP_RESET)

    def post(self, *args):
        self._command("post", args, SNDCTL_DSP_POST)

    def setparameters(self, *args):
        fd = self._check()
        _parse("setparameters", args, 3, 4)
        wanted = [_int(a) for a in args[:3]]
        strict = len(args) == 4 and bool(args[3])
        got = []
        for what, request, value in zip(
                ("format", "channels", "rate"),
                (SNDCTL_DSP_SETFMT, SNDCTL_DSP_CHANNELS, SNDCTL_DSP_SPEED),
                wanted):
            set_to, = _ints(fd, request, value)
            if strict and set_to != value:
                raise OSSAudioError(f"unable to set requested {what} "
                                    f"(wanted {value}, got {set_to})")
            got.append(set_to)
        return tuple(got)

    def _space(self):
        """-> (samples the buffer holds, samples free in it)."""
        fd = self._check()
        sample = _SAMPLE_SIZE.get(_ints(fd, SNDCTL_DSP_SETFMT, 0)[0], 0)
        frame = sample and sample * _ints(fd, SNDCTL_DSP_CHANNELS, 0)[0]
        if not frame:
            from errno import EOPNOTSUPP
            raise OSError(EOPNOTSUPP, _os.strerror(EOPNOTSUPP))
        _, total, size, free = _ints(fd, SNDCTL_DSP_GETOSPACE, 0, 0, 0, 0)
        return total * size, free, frame

    def bufsize(self):
        total, _, frame = self._space()
        return total // frame

    def obufcount(self):
        total, free, frame = self._space()
        return (total - free) // frame

    def obuffree(self):
        _, free, frame = self._space()
        return free // frame

    def getptr(self):
        fd = self._check()
        return _ints(fd, SNDCTL_DSP_GETIPTR if self._mode == "r"
                     else SNDCTL_DSP_GETOPTR, 0, 0, 0)


@_opaque_type
class oss_mixer_device(_Device):
    __slots__ = ()

    def _mask(self, name, args, request):
        fd = self._check()
        _parse(name, args, 0, 0)
        return _ints(fd, request, 0)[0]

    def controls(self, *args):
        return self._mask("controls", args, _SOUND_MIXER_READ_DEVMASK)

    def stereocontrols(self, *args):
        return self._mask("stereocontrols", args, _SOUND_MIXER_READ_STEREODEVS)

    def reccontrols(self, *args):
        return self._mask("reccontrols", args, _SOUND_MIXER_READ_RECMASK)

    def get(self, *args):
        fd = self._check()
        _parse("get", args, 1, 1)
        channel = _channel(_int(args[0]))
        volume, = _ints(fd, _MIXER_READ | channel, 0)
        return volume & 0xff, (volume >> 8) & 0xff

    def set(self, *args):
        fd = self._check()
        _parse("set", args, 2, 2)
        channel = _int(args[0])
        pair = args[1]
        if not hasattr(type(pair), "__getitem__") or isinstance(pair, dict):
            raise TypeError("set() argument 2 must be 2-item sequence, not "
                            + ("None" if pair is None else type(pair).__name__))
        if len(pair) != 2:
            raise TypeError("set() argument 2 must be sequence of length 2, "
                            f"not {len(pair)}")
        left, right = _int(pair[0]), _int(pair[1])
        _channel(channel)
        if not (0 <= left <= 100 and 0 <= right <= 100):
            raise OSSAudioError("Volumes must be between 0 and 100.")
        volume, = _ints(fd, _MIXER_WRITE | channel, right << 8 | left)
        return volume & 0xff, (volume >> 8) & 0xff

    def get_recsrc(self, *args):
        return self._mask("get_recsrc", args, _SOUND_MIXER_READ_RECSRC)

    def set_recsrc(self, *args):
        return self._set("set_recsrc", args, _SOUND_MIXER_WRITE_RECSRC)


def _channel(channel):
    if not 0 <= channel <= SOUND_MIXER_NRDEVICES:
        raise OSSAudioError("Invalid mixer channel specified.")
    return channel


def open(*args):
    _parse("open", args, 1, 2)
    args = [_string("open", i, a) for i, a in enumerate(args, 1)]
    mode = args.pop()
    flags = _MODES.get(mode)
    if flags is None:
        raise OSSAudioError("mode must be 'r', 'w', or 'rw'")
    name = args[0] if args else _os.environ.get("AUDIODEV", "/dev/dsp")
    # Not to hang on a device that is open already; reads and writes block.
    fd = _os.open(name, flags | _os.O_NONBLOCK)
    try:
        _fcntl(fd, _F_SETFL, 0)
        _ints(fd, SNDCTL_DSP_GETFMTS, 0)
    except OSError as e:
        _os.close(fd)
        raise OSError(e.errno, e.strerror, name) from None
    self = object.__new__(_Audio)
    self._fd = fd
    self._name = name
    self._mode = mode
    return self


def openmixer(*args):
    _parse("", args, 0, 1)
    name = (_string("", 1, args[0]) if args
            else _os.environ.get("MIXERDEV", "/dev/mixer"))
    fd = _os.open(name, _os.O_RDWR)
    self = object.__new__(_Mixer)
    self._fd = fd
    return self


_freeze_type(oss_audio_device)
_freeze_type(oss_mixer_device)
_Audio = oss_audio_device
_Mixer = oss_mixer_device
del oss_audio_device, oss_mixer_device, _freeze_type, _opaque_type

import _impcore
_impcore._as_builtins(globals())
del _impcore
