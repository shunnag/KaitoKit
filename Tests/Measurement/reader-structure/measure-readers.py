from pathlib import Path
import argparse, gzip, io, json, statistics, struct, subprocess, tarfile, zipfile, zlib

def crc16(data):
    value=0
    for b in data:
        value ^= b
        for _ in range(8): value=(value >> 1) ^ (0xA001 if value & 1 else 0)
    return value

def make_inputs(root):
    root.mkdir(parents=True,exist_ok=True)
    payload=bytes(range(64)); crc=crc16(payload)
    for level,encoding in [(0,'ascii'),(0,'cp932'),(2,'ascii')]:
        archive=bytearray()
        for i in range(10000):
            name=(f'pages/page-{i:05d}.jpg' if encoding=='ascii' else f'書庫/第{i:05d}頁.jpg').encode(encoding)
            date=((2024-1980)<<25)|(2<<21)|(29<<16)|(12<<11)
            common=b'-lh0-'+struct.pack('<III',len(payload),len(payload),date if level==0 else 1709164800)+bytes([0x20,level])
            if level==0:
                body=common+bytes([len(name)])+name+struct.pack('<H',crc)+b'M'
                header=bytes([len(body),sum(body)&255])+body
            else:
                extension=b'\x01'+name+b'\0\0'
                header=struct.pack('<H',26+len(extension))+common+struct.pack('<H',crc)+b'M'+struct.pack('<H',len(extension))+extension
            archive.extend(header); archive.extend(payload)
        archive.append(0)
        (root/f'lha-{level}-{encoding}.lzh').write_bytes(archive)
    buf=io.BytesIO()
    with tarfile.open(fileobj=buf,mode='w',format=tarfile.USTAR_FORMAT) as archive:
        for i in range(10000):
            info=tarfile.TarInfo(f'pages/page-{i:05d}.jpg');info.size=len(payload);info.mtime=1709164800
            archive.addfile(info,io.BytesIO(payload))
    (root/'tar-10000.tar').write_bytes(buf.getvalue())
    (root/'tar-10000.tar.gz').write_bytes(gzip.compress(buf.getvalue(),mtime=0))
    page=bytes((i*17+(i>>4))&255 for i in range(65536))
    for compression,name in [(zipfile.ZIP_STORED,'stored'),(zipfile.ZIP_DEFLATED,'deflate')]:
        with zipfile.ZipFile(root/f'zip-{name}.zip','w',compression=compression) as archive:
            for i in range(200):archive.writestr(f'page-{i:03d}.jpg',page)
    make_sequential_inputs(root,'10000x64',[(f'page-{i:05d}.jpg',payload) for i in range(10000)])
    make_sequential_inputs(root,'200x64k',[(f'page-{i:05d}.jpg',page) for i in range(200)])
    (root/'cpio-crc-1x64m.cpio').write_bytes(cpio_new([('large.bin',page*1024)],b'070702'))

def cpio_new(members,magic):
    def record(name,data,mode,inode):
        check=sum(data)&0xffffffff if magic==b'070702' else 0
        fields=[inode,mode,501,20,1,1709164800 if inode else 0,len(data),0,0,0,0,len(name)+1,check]
        head=magic+b''.join(b'%08X'%field for field in fields)+name+b'\0'
        return head+bytes(-len(head)%4)+data+bytes(-len(data)%4)
    archive=bytearray()
    for i,(name,data) in enumerate(members):archive.extend(record(name.encode(),data,0o100644,i+1))
    archive.extend(record(b'TRAILER!!!',b'',0,0))
    return bytes(archive)+bytes(-len(archive)%512)

def ar_archive(members,extended):
    archive=bytearray(b'!<arch>\n')
    for name,data in members:
        name=name.encode();inline=name+bytes(-len(name)%4) if extended else b''
        field=b'#1/%d'%len(inline) if extended else name+b'/'
        archive.extend(b'%-16s%-12d%-6d%-6d%-8o%-10d`\n'%(field,1709164800,501,20,0o100644,len(inline)+len(data)))
        archive.extend(inline+data+b'\n'*((len(inline)+len(data))%2))
    return bytes(archive)

def arj_header(name,file_type,data):
    date=((2024-1980)<<25)|(2<<21)|(29<<16)|(12<<11)
    basic=struct.pack('<8BIIIIHHH',30,11,1,0,0x10,0,file_type,0,date,len(data),len(data),zlib.crc32(data),0,0,0)+name+b'\0\0'
    return b'\x60\xea'+struct.pack('<H',len(basic))+basic+struct.pack('<IH',zlib.crc32(basic),0)

def make_sequential_inputs(root,label,members):
    # header と本文が交互に並ぶ形式。10000x64 は窓一つに多数の header が入り、200x64k は一つしか入らない。
    (root/f'cpio-newc-{label}.cpio').write_bytes(cpio_new(members,b'070701'))
    (root/f'cpio-crc-{label}.cpio').write_bytes(cpio_new(members,b'070702'))
    (root/f'ar-gnu-{label}.a').write_bytes(ar_archive(members,False))
    (root/f'ar-bsd-{label}.a').write_bytes(ar_archive(members,True))
    archive=bytearray(arj_header(b'measure.arj',2,b''))
    for name,data in members:archive.extend(arj_header(name.encode(),0,data)+data)
    (root/f'arj-{label}.arj').write_bytes(bytes(archive)+b'\x60\xea\0\0')

def bench(before,after,inputs,output):
    report={'before':before,'after':after,'cases':[]}
    for path in sorted(inputs.iterdir()):
        shas=[subprocess.check_output([exe,'sha',str(path)]) for exe in [before,after]]
        if shas[0]!=shas[1]:raise RuntimeError('SHA difference: '+str(path))
        measures={variant: {'open':[],'extract':[]} for variant in ['before','after']}
        for turn in range(6):
            order=[('before',before),('after',after)]
            if turn%2:order.reverse()
            for variant,exe in order:
                result=subprocess.check_output([exe,'bench',str(path),'5'],text=True)
                for line in result.splitlines():
                    key,value=line.split('\t',1)
                    if key in ['open-median-ms','extract-median-ms']:
                        measures[variant]['open' if key.startswith('open') else 'extract'].append(float(value))
        case={'input':path.name,'sha_matches':True,'measurements':measures}
        for metric in ['open','extract']:
            old=statistics.median(measures['before'][metric]);new=statistics.median(measures['after'][metric])
            case[metric]={'before_median_ms':old,'after_median_ms':new,'ratio':new/old}
        report['cases'].append(case)
        output.write_text(json.dumps(report,ensure_ascii=False,indent=2)+'\n')
        print(path.name,json.dumps({metric:case[metric] for metric in ['open','extract']}),flush=True)

parser=argparse.ArgumentParser()
parser.add_argument('mode',choices=['generate','compare']);parser.add_argument('directory',type=Path)
parser.add_argument('--before');parser.add_argument('--after');parser.add_argument('--output',type=Path)
args=parser.parse_args()
if args.mode=='generate':make_inputs(args.directory)
else:bench(args.before,args.after,args.directory,args.output)
