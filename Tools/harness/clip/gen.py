import zlib, struct, sys, os
os.chdir(sys.argv[1])
text = "안녕하세요 Naru 클립보드\n둘째 줄 😀👍🏽 é end"
open("ko.txt","w",encoding="utf-8").write(text)
# server-side CF_UNICODETEXT (CRLF, NUL terminated)
open("ko.u16","wb").write(text.replace("\n","\r\n").encode("utf-16-le")+b"\0\0")
def png(w,h,rgba):
    raw=b"".join(b"\0"+bytes(rgba[y*w*4:(y+1)*w*4]) for y in range(h))
    def ch(t,d): return struct.pack(">I",len(d))+t+d+struct.pack(">I",zlib.crc32(t+d)&0xffffffff)
    return b"\x89PNG\r\n\x1a\n"+ch(b"IHDR",struct.pack(">IIBBBBB",w,h,8,6,0,0,0))+ch(b"IDAT",zlib.compress(raw))+ch(b"IEND",b"")
W,H=37,23
px=[]
for y in range(H):
    for x in range(W):
        px+= [ (x*7)&255, (y*11)&255, (x*y)&255, 255 if x<30 else 128 ]
open("img.png","wb").write(png(W,H,px))
# 24-bit bottom-up DIB of the same picture (opaque)
stride=(W*3+3)&~3
rows=b""
for y in range(H-1,-1,-1):
    r=b""
    for x in range(W):
        i=(y*W+x)*4; r+=bytes([px[i+2],px[i+1],px[i]])
    rows+=r+b"\0"*(stride-len(r))
hdr=struct.pack("<IiiHHIIiiII",40,W,H,1,24,0,len(rows),2835,2835,0,0)
open("img.dib","wb").write(hdr+rows)
html_frag='<b>굵게</b> <i>italic</i> 😀'
open("frag.html","w",encoding="utf-8").write("<html><body>"+html_frag+"</body></html>")
# server-side CF_HTML
doc="<html><body>\r\n<!--StartFragment-->"+html_frag+"<!--EndFragment-->\r\n</body></html>"
hdr_t="Version:0.9\r\nStartHTML:%010d\r\nEndHTML:%010d\r\nStartFragment:%010d\r\nEndFragment:%010d\r\n"
L=len(hdr_t%(0,0,0,0))
b=doc.encode()
sf=L+b.index(b"<!--StartFragment-->")+len("<!--StartFragment-->"); ef=L+b.index(b"<!--EndFragment-->")
open("frag.cfhtml","wb").write((hdr_t%(L,L+len(b),sf,ef)).encode()+b+b"\0")
rtf=r"{\rtf1\ansi\deff0 {\fonttbl {\f0 Helvetica;}} \f0 Hello \b bold\b0 呢0?䑔4?}"
open("doc.rtf","w").write(rtf)
open("doc.rtf0","wb").write(rtf.encode()+b"\0")
# UTF-16 (with BOM) HTML as some applications write it
open("u16.html","wb").write("<html><body><b>굵게 UTF16</b></body></html>".encode("utf-16"))
# two-session tests: distinct texts per server
for tag, txt in (("a", "세션 A 텍스트 🅰️"), ("b", "세션 B 텍스트 🅱️ longer")):
    open(tag + ".txt", "w", encoding="utf-8").write(txt)
    open(tag + ".u16", "wb").write(txt.encode("utf-16-le") + b"\0\0")
open("mac.txt", "w", encoding="utf-8").write("맥에서 복사 📋")
open("mac.u16", "wb").write("맥에서 복사 📋".encode("utf-16-le") + b"\0\0")
