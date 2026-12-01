"""Offline codec experiment. Arguments: probe-library amrnb-library amrwb-library wb-encoder-library.
Requires PyAV. Runs each deterministic packet through an independent reset codec path.
"""
import array
import csv
import ctypes as c
import hashlib
from pathlib import Path
import sys
import av

def library(path):
    return c.CDLL(str(Path(path).resolve()))

def bind(lib, name, result, *args):
    fn = getattr(lib, name)
    fn.restype, fn.argtypes = result, list(args)
    return fn

ptr, integer = c.c_void_p, c.c_int
probe, nb, wb, wb_encoder = map(library, sys.argv[1:5])
start = bind(probe, "nx_open", integer, integer, c.c_float)
close = bind(probe, "nx_close", None, integer)
encode = bind(probe, "nx_encode", integer, integer, ptr, ptr, integer)
decode = bind(probe, "nx_decode", integer, integer, ptr, integer, ptr)

def resample(samples, hz):
    frame = av.AudioFrame(format="flt", layout="mono", samples=len(samples))
    frame.sample_rate = 38400
    frame.planes[0].update(bytes(samples))
    converter = av.AudioResampler(format="s16", layout="mono", rate=hz)
    result = array.array("h")
    for part in converter.resample(frame) + converter.resample(None):
        result.frombytes(bytes(part.planes[0])[:part.samples*2])
    return result

def vocode(samples, wide, mode):
    samples_per_frame = 320 if wide else 160
    if wide:
        enc = bind(wb_encoder,"E_IF_init",ptr)()
        dec = bind(wb,"D_IF_init",ptr)()
        put = bind(wb_encoder,"E_IF_encode",integer,ptr,integer,ptr,ptr,integer)
        get = bind(wb,"D_IF_decode",None,ptr,ptr,ptr,integer)
        enc_exit = bind(wb_encoder,"E_IF_exit",None,ptr)
        dec_exit = bind(wb,"D_IF_exit",None,ptr)
    else:
        enc = bind(nb,"Encoder_Interface_init",ptr,integer)(0)
        dec = bind(nb,"Decoder_Interface_init",ptr)()
        put = bind(nb,"Encoder_Interface_Encode",integer,ptr,integer,ptr,ptr,integer)
        get = bind(nb,"Decoder_Interface_Decode",None,ptr,ptr,ptr,integer)
        enc_exit = bind(nb,"Encoder_Interface_exit",None,ptr)
        dec_exit = bind(nb,"Decoder_Interface_exit",None,ptr)
    result = array.array("h")
    samples.extend([0]*(-len(samples)%samples_per_frame))
    encoded = (c.c_uint8*128)()
    decoded = (c.c_int16*samples_per_frame)()
    try:
        for i in range(0,len(samples),samples_per_frame):
            block = (c.c_int16*samples_per_frame).from_buffer(samples,i*2)
            assert put(enc,mode,block,encoded,0) > 0
            get(dec,encoded,decoded,0)
            result.extend(decoded)
    finally:
        enc_exit(enc)
        dec_exit(dec)
    return result

def transmit(packet, rate, shift):
    h = start(rate,38400)
    assert h >= 0
    try:
        n = encode(h,packet,None,0)
        assert n > 0
        buf = (c.c_float*n)()
        assert encode(h,packet,buf,n) == n
        result = array.array("f",[0.]*(38400+shift))
        result.extend(buf)
        result.extend([0.]*38400)
        return result
    finally:
        close(h)

def receive(samples, hz, packet, rate):
    h = start(rate,hz)
    assert h >= 0
    received = (c.c_uint8*18)()
    try:
        for i in range(0,len(samples),512):
            count = min(512,len(samples)-i)
            buf = (c.c_float*count).from_buffer(samples,i*4)
            n = decode(h,buf,count,received)
            if n == 18 and bytes(received) == packet:
                return True
        return False
    finally:
        close(h)

writer = csv.writer(sys.stdout,lineterminator="\n")
writer.writerow(["gross_bps","path","exact","attempted"])
for rate in (20,100,300,600,1200,2400):
    counts = {}
    for i in range(3):
        header = b"NX"+bytes([i])+(194703).to_bytes(4,"big")
        packet = header+hashlib.sha256(header).digest()[:11]
        tx = transmit(packet,rate,137*i)
        for path,hz,mode in [("PCM",38400,None),("NB band only",8000,None),
                              ("AMR-NB 4.75",8000,0),("AMR-NB 12.2",8000,7),
                              ("WB band only",16000,None),("AMR-WB 6.60",16000,0),
                              ("AMR-WB 23.85",16000,8)]:
            rx = tx
            if hz != 38400:
                pcm = resample(tx,hz)
                if mode is not None:
                    pcm = vocode(pcm,hz == 16000,mode)
                rx = array.array("f",(v/32768 for v in pcm))
            counts[path] = counts.get(path,0)+int(receive(rx,hz,packet,rate))
    for path,count in counts.items():
        writer.writerow([rate,path,count,3])

