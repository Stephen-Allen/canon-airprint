# Send an mDNS PTR query for AirPrint (IPP) services on the local network and list who answers.
# Usage: python tests/mdns_query.py   (run from a machine on the same LAN as the print server)
import socket, struct, time
def qname(n): return b"".join(bytes([len(p)])+p.encode() for p in n.split("."))+b"\0"
def read_name(d, o):
    parts=[]; jumped=False; end=o
    while True:
        l=d[o]
        if l==0: o+=1; break
        if l&0xC0==0xC0:
            if not jumped: end=o+2
            o=((l&0x3F)<<8)|d[o+1]; jumped=True; continue
        parts.append(d[o+1:o+1+l].decode(errors="replace")); o+=1+l
    return ".".join(parts), (end if jumped else o)
names=["_universal._sub._ipp._tcp.local","_ipp._tcp.local"]
pkt=struct.pack(">HHHHHH",0,0,len(names),0,0,0)+b"".join(qname(n)+struct.pack(">HH",12,0x8001) for n in names)
s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(("",0)); s.settimeout(0.5)
s.sendto(pkt,("224.0.0.251",5353))
seen=set(); t=time.time()
while time.time()-t<3:
    try: d,a=s.recvfrom(9000)
    except socket.timeout: continue
    qd,an=struct.unpack(">HH",d[4:8]); o=12
    for _ in range(qd): _,o=read_name(d,o); o+=4
    for _ in range(an):
        n,o=read_name(d,o); typ,_,_,rl=struct.unpack(">HHIH",d[o:o+10]); o+=10
        if typ==12: seen.add((a[0], n, read_name(d,o)[0]))
        o+=rl
for x in sorted(seen): print(*x, sep="  |  ")
print("answers:", len(seen))
