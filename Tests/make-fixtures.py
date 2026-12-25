import pathlib,sys,zipfile
p=pathlib.Path(sys.argv[1]);p.mkdir(parents=True,exist_ok=True)
payload=b"download-integrity-sample-"*2000
with zipfile.ZipFile(p/"good.zip","w",compression=zipfile.ZIP_STORED) as z:
    z.writestr("sample.bin",payload)
b=bytearray((p/"good.zip").read_bytes()); i=b.index(payload);b[i+10]^=1
(p/"corrupt.zip").write_bytes(b)
(p/"truncated.zip").write_bytes((p/"good.zip").read_bytes()[:-1])
zipfile.ZIP64_LIMIT=1024
with zipfile.ZipFile(p/"zip64.zip","w",compression=zipfile.ZIP_DEFLATED) as z:
    z.writestr("large.bin",payload)
