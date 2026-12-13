"""Generate an achromatic, lossless 10-bit BT.2100 PQ test vector and verify the decoder."""
from array import array
import json
from pathlib import Path
import subprocess
import sys

m1, m2 = 2610/16384, 2523/32
c1, c2, c3 = 3424/4096, 2413/128, 2392/128

def pq(nits):
    p = (nits/10000)**m1
    return round(1023*((c1+c2*p)/(1+c3*p))**m2)

def luminance(code):
    p = (code/1023)**(1/m2)
    return 10000*(max(p-c1,0)/(c2-c3*p))**(1/m1)

def main():
    if sys.byteorder != "little":
        raise RuntimeError("requires little-endian")
    w, h, size = 1920, 1080, 256
    luma = array('H',[0])*(w*h)
    for x, nits in zip((480,960,1440),(100,203,400)):
        code = pq(nits)
        print(nits, code, round(luminance(code),3))
        for y in range((h-size)//2,(h+size)//2):
            pos = y*w+x-size//2
            luma[pos:pos+size] = array('H',[code])*size
    raw = luma.tobytes() + (array('H',[512])*(w*h//2)).tobytes()
    folder = Path(__file__).resolve().parents[1] / ".build"
    folder.mkdir(exist_ok=True)
    name = str(folder / "PQ-100-203-400.avif")
    tags = ["-color_range","pc","-colorspace","bt2020nc","-color_primaries","bt2020","-color_trc","smpte2084"]
    subprocess.run(["ffmpeg","-v","error","-y","-f","rawvideo","-pix_fmt","yuv420p10le","-s",f"{w}x{h}",*tags,
                    "-i","-","-frames:v","1","-c:v","libaom-av1","-still-picture","1","-cpu-used","6","-crf","0",
                    "-b:v","0",*tags,name],input=raw,check=True)
    stream = json.loads(subprocess.check_output(["ffprobe","-v","error","-show_streams","-of","json",name]))['streams'][0]
    for key, value in zip(tags[::2],tags[1::2]):
        key = key[1:].replace("colorspace","color_space").replace("color_trc","color_transfer")
        if stream[key] != value:
            raise ValueError((key,stream[key]))
    data = subprocess.check_output(["ffmpeg","-v","error","-i",name,"-pix_fmt","yuv420p10le","-f","rawvideo","-"])
    if data != raw:
        raise ValueError("Decoded planes differ from test vector")
    print("Verified all Y/Cb/Cr samples and PQ tags", name)

if __name__ == "__main__":
    main()
