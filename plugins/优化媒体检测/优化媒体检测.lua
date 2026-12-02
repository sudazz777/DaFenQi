-- DaFenQi Plugin Version: 1.0.1
-- DaFenQi 0.2: macOS shared optimized-media scanner and selective cleaner.
-- Only validated CacheClip/OptimizedMedia groups are eligible. No project ownership is inferred.
local moduleMode = (...) == 'DaFenQiCore'
local ffi = require('ffi')
assert(ffi.os == 'OSX' and ffi.abi('64bit'), '此版本仅支持 64 位 macOS。')
local bit = require('bit')
if not pcall(ffi.typeof, 'df_stat') then ffi.cdef[[
typedef struct { long sec; long nsec; } df_timespec;
typedef struct {
 int dev; unsigned short mode; unsigned short nlink; unsigned long long ino;
 unsigned int uid; unsigned int gid; int rdev;
 df_timespec atime; df_timespec mtime; df_timespec ctime; df_timespec birthtime;
 long long size; long long blocks; int blksize; unsigned int flags;
 unsigned int gen; int lspare; long long qspare[2];
} df_stat;
typedef struct {
 unsigned long long ino; unsigned long long seekoff; unsigned short reclen;
 unsigned short namlen; unsigned char type; char name[1024];
} df_dirent;
int open(const char *, int, ...);
int openat(int, const char *, int, ...);
int close(int);
int dup(int);
int fstatat(int, const char *, df_stat *, int);
int df_fstatat(int, const char *, df_stat *, int) __asm__("fstatat$INODE64");
void *fdopendir(int);
void *df_fdopendir(int) __asm__("fdopendir$INODE64");
int closedir(void *);
df_dirent *df_readdir(void *) __asm__("readdir$INODE64");
df_dirent *readdir(void *);
char *strerror(int);
]] end
local C = ffi.C
local readdir = ffi.arch == 'arm64' and C.readdir or C.df_readdir
local fstatat = ffi.arch == 'arm64' and C.fstatat or C.df_fstatat
local fdopendir = ffi.arch == 'arm64' and C.fdopendir or C.df_fdopendir
local DIR_FLAGS = bit.bor(0x100, 0x100000, 0x1000000)
local M = {}
local function fail(message) error(message .. '（' .. ffi.string(C.strerror(ffi.errno())) .. '）', 0) end
local function scoped(fd, fn)
    local ok, a, b = pcall(fn, fd)
    C.close(fd)
    if not ok then error(a, 0) end
    return a, b
end
local function stat(fd, name)
    local s = ffi.new('df_stat[1]')
    if fstatat(fd, name, s, 0x20) ~= 0 then fail('无法读取 ' .. name) end
    return s[0]
end
local function kind(s) return bit.band(s.mode, 0xF000) end
local function identity(s)
    return tostring(s.dev) .. ':' .. tostring(s.ino)
end
local function signature(s)
    return identity(s) .. ':' .. tostring(s.size) .. ':' .. tostring(s.mtime.sec)
        .. ':' .. tostring(s.mtime.nsec) .. ':' .. tostring(s.ctime.sec) .. ':' .. tostring(s.ctime.nsec)
end
local function childdir(fd, name)
    local out = C.openat(fd, name, DIR_FLAGS)
    if out < 0 then fail('无法打开目录（不接受符号链接）：' .. name) end
    return out
end
local function names(fd)
    -- A separately opened descriptor gives each listing an independent directory offset.
    local listingfd=childdir(fd,'.')
    local stream = fdopendir(listingfd)
    if stream == nil then C.close(listingfd);fail('无法列出目录') end
    local result = {}
    while true do
        ffi.errno(0)
        local d = readdir(stream)
        if d == nil then
            local err = ffi.errno()
            C.closedir(stream)
            if err ~= 0 then ffi.errno(err); fail('目录读取未完成') end
            break
        end
        local n = tonumber(d.namlen)
        if n < 1 or n > 1023 then C.closedir(stream); error('不支持的目录记录格式', 0) end
        local name = ffi.string(d.name, n)
        if name ~= '.' and name ~= '..' then result[#result+1] = name end
    end
    table.sort(result)
    return result
end
local function openAbsolute(path)
    assert(type(path) == 'string' and path:sub(1,1) == '/' and not path:find('%z'), '需要绝对缓存路径。')
    local fd = C.open('/', DIR_FLAGS)
    if fd < 0 then fail('无法打开根目录') end
    for part in path:gmatch('[^/]+') do
        if part == '..' or part == '.' then C.close(fd); error('缓存路径不能包含 . 或 ..', 0) end
        local ok, nextfd = pcall(childdir, fd, part)
        C.close(fd)
        if not ok then error(nextfd, 0) end
        fd = nextfd
    end
    return fd
end
local function hash(name) return #name == 32 and name:match('^[0-9a-fA-F]+$') end
local function inspectGroup(fd, name)
    assert(hash(name), '分组名称格式不受支持。')
    local gs = stat(fd, name)
    assert(kind(gs) == 0x4000, '分组不是普通目录。')
    return scoped(childdir(fd, name), function(gfd)
        local row = {id=name, identity=identity(gs), files={}, metadata={}, variants={}, count=0, bytes=0, allocated=0}
        local function finderMetadata(parent,name,variant)
            if name~='.DS_Store' then return false end
            local fs=stat(parent,name)
            assert(kind(fs)==0x8000 and fs.nlink==1,'Finder 元数据不是普通文件。')
            row.metadata[#row.metadata+1]={variant=variant,name=name,signature=signature(fs)}
            row.bytes=row.bytes+tonumber(fs.size);row.allocated=row.allocated+tonumber(fs.blocks)*512
            return true
        end
        for _, variant in ipairs(names(gfd)) do
            if not finderMetadata(gfd,variant,'') then
            assert(hash(variant), '分组中存在无法识别的项目：' .. variant)
            local vs = stat(gfd, variant)
            assert(kind(vs) == 0x4000, '格式目录不是普通目录：' .. variant)
            row.variants[#row.variants+1] = {name=variant, identity=identity(vs)}
            scoped(childdir(gfd, variant), function(vfd)
                for _, file in ipairs(names(vfd)) do
                    if not finderMetadata(vfd,file,variant) then
                    assert(file:match('^%d%d%d%d%d%d%d%d%d%d%.dvcc$'), '存在非优化帧文件：' .. file)
                    local fs = stat(vfd, file)
                    assert(kind(fs) == 0x8000 and fs.nlink == 1, '拒绝符号链接、硬链接或特殊文件：' .. file)
                    row.files[#row.files+1] = {variant=variant, name=file, signature=signature(fs)}
                    row.count = row.count + 1
                    row.bytes = row.bytes + tonumber(fs.size)
                    row.allocated = row.allocated + tonumber(fs.blocks) * 512
                    end
                end
            end)
            end
        end
        assert(row.count > 0, '分组中没有优化媒体帧。')
        return row
    end)
end
function M.cacheFromSettings(settings)
    for _, key in ipairs({'perfCacheClipsLocation', 'cacheDir'}) do
        local v = settings and settings[key]
        if type(v) == 'string' and v:sub(1,1) == '/' then return v:gsub('/+$', '') end
    end
    error('Resolve 未提供缓存路径。请在项目设置中确认缓存文件位置。', 0)
end
function M.scan(cache)
    assert(not cache:match('/OptimizedMedia/?$'), '请输入缓存根目录，而不是 OptimizedMedia 子目录。')
    return scoped(openAbsolute(cache), function(cfd)
        local ok, ofd = pcall(childdir, cfd, 'OptimizedMedia')
        if not ok then
            local probe=ffi.new('df_stat[1]')
            local code=fstatat(cfd,'OptimizedMedia',probe,0x20)
            if code ~= 0 and ffi.errno() == 2 then return {cache=cache, rows={}, rejected={}, absent=true} end
            error(ofd, 0)
        end
        return scoped(ofd, function(root)
            local result={cache=cache, rootIdentity=identity(stat(root,'.')), rows={}, rejected={}}
            for _, name in ipairs(names(root)) do
                if not (name=='.DS_Store' and kind(stat(root,name))==0x8000) then
                local good, row = pcall(inspectGroup, root, name)
                if good then result.rows[#result.rows+1]=row
                else result.rejected[#result.rejected+1]={id=name, reason=tostring(row)} end
                end
            end
            return result
        end)
    end)
end
local function same(a,b)
    if a.identity ~= b.identity or #a.files ~= #b.files or #a.variants ~= #b.variants or #a.metadata~=#b.metadata then return false end
    for i,f in ipairs(a.files) do
        local g=b.files[i]
        if f.variant ~= g.variant or f.name ~= g.name or f.signature ~= g.signature then return false end
    end
    for i,v in ipairs(a.variants) do
        if v.name ~= b.variants[i].name or v.identity ~= b.variants[i].identity then return false end
    end
    for i,m in ipairs(a.metadata) do
        local n=b.metadata[i]
        if m.variant~=n.variant or m.name~=n.name or m.signature~=n.signature then return false end
    end
    return true
end
-- Cocoa chooses the correct volume's Trash; it never empties the Trash.
ffi.cdef[[
void *objc_getClass(const char *);
void *sel_registerName(const char *);
void objc_msgSend(void);
]]
local foundation
local function objcCall(object, selector, ctype, ...)
    return ffi.cast(ctype,C.objc_msgSend)(object,C.sel_registerName(selector),...)
end
function M.nativeTrash(path)
    foundation=foundation or ffi.load('/System/Library/Frameworks/Foundation.framework/Foundation',true)
    local pool=objcCall(C.objc_getClass('NSAutoreleasePool'),'new','void *(*)(void *,void *)')
    local ok,result=pcall(function()
        local string=objcCall(C.objc_getClass('NSString'),'stringWithUTF8String:','void *(*)(void *,void *,const char *)',path)
        local url=objcCall(C.objc_getClass('NSURL'),'fileURLWithPath:','void *(*)(void *,void *,void *)',string)
        local manager=objcCall(C.objc_getClass('NSFileManager'),'defaultManager','void *(*)(void *,void *)')
        local dest,err=ffi.new('void *[1]'),ffi.new('void *[1]')
        local moved=objcCall(manager,'trashItemAtURL:resultingItemURL:error:','signed char(*)(void *,void *,void *,void **,void **)',url,dest,err)
        if moved==0 then
            local description=objcCall(err[0],'localizedDescription','void *(*)(void *,void *)')
            local message=objcCall(description,'UTF8String','const char *(*)(void *,void *)')
            error(message~=nil and ffi.string(message) or '无法移到废纸篓。',0)
        end
        local destPath=objcCall(dest[0],'path','void *(*)(void *,void *)')
        local value=objcCall(destPath,'UTF8String','const char *(*)(void *,void *)')
        return value~=nil and ffi.string(value) or '<macOS 废纸篓>'
    end)
    objcCall(pool,'drain','void(*)(void *,void *)')
    if not ok then error(result,0) end
    return result
end
function M.moveSelected(scan, ids, confirmed, mover)
    assert(confirmed==true,'必须先确认具体清理清单。')
    assert(#ids>0,'请先选择优化媒体。')
    local byID,seen={},{}
    for _,row in ipairs(scan.rows) do byID[row.id]=row end
    for _,id in ipairs(ids) do assert(byID[id] and not seen[id],'选择无效，请重新扫描。');seen[id]=true end
    return scoped(openAbsolute(scan.cache),function(cfd)
        return scoped(childdir(cfd,'OptimizedMedia'),function(root)
            assert(identity(stat(root,'.'))==scan.rootIdentity,'目录已被替换，请重新扫描。')
            for _,id in ipairs(ids) do assert(same(byID[id],inspectGroup(root,id)),'媒体在扫描后发生变化，请停止生成优化媒体并重新扫描：'..id) end
            local result={moved=0,files=0,bytes=0,destinations={},errors={}}
            for _,id in ipairs(ids) do
                -- Revalidate each group immediately before its reversible move.
                local ok,destination=pcall(function()
                    assert(same(byID[id],inspectGroup(root,id)),'优化媒体已变化。')
                    return (mover or M.nativeTrash)(scan.cache..'/OptimizedMedia/'..id)
                end)
                if ok then
                    result.moved=result.moved+1;result.files=result.files+byID[id].count
                    result.bytes=result.bytes+byID[id].allocated
                    result.destinations[#result.destinations+1]={source=scan.cache..'/OptimizedMedia/'..id,destination=destination}
                else result.errors[#result.errors+1]=id..'：'..tostring(destination) end
            end
            return result
        end)
    end)
end
function M.size(bytes)
    local n,units=bytes,{'B','KiB','MiB','GiB','TiB'}
    local i=1
    while n>=1024 and i<#units do n=n/1024; i=i+1 end
    return string.format('%.2f %s',n,units[i])
end

local function le32(s,i)
    local a,b,c,d=s:byte(i,i+3)
    if not d then return nil end
    return a+b*256+c*65536+d*16777216
end
local function be32(s,i)
    local a,b,c,d=s:byte(i,i+3)
    if not d then return nil end
    return d+c*256+b*65536+a*16777216
end
local function tcFrames(tc,fps)
    if type(tc)~='string' or not fps then return nil end
    local h,m,s,f=tc:match('^(%d%d):(%d%d):(%d%d):(%d%d)$')
    if not h then return nil end
    return ((tonumber(h)*60+tonumber(m))*60+tonumber(s))*math.floor(fps+0.5)+tonumber(f)
end
function M.readFrameHeader(path)
    local file=io.open(path,'rb')
    if not file then return nil end
    local data=file:read(1024);file:close()
    if not data or data:sub(9,12)~='DVCC' then return nil end
    local result={}
    local i=13
    while i+7<=#data do
        local key,length=le32(data,i),le32(data,i+4)
        i=i+8
        if not length or length>1024 or i+length-1>#data then break end
        local value=data:sub(i,i+length-1)
        if key==110 then result.tc=value end
        if key==107 and length==4 then
            local f=ffi.new('float[1]');ffi.copy(f,value,4)
            result.fps=tonumber(f[0])
        end
        i=i+length
    end
    return result
end
function M.fingerprint(scan)
    for _,row in ipairs(scan.rows) do
        row.fingerprints={}
        for _,variant in ipairs(row.variants) do
            local first,last,count=nil,nil,0
            for _,file in ipairs(row.files) do
                if file.variant==variant.name then
                    local n=tonumber(file.name:sub(1,10))
                    first=first and math.min(first,n) or n
                    last=last and math.max(last,n) or n
                    count=count+1
                end
            end
            if first==0 and last+1==count then
                local path=scan.cache..'/OptimizedMedia/'..row.id..'/'..variant.name..'/0000000000.dvcc'
                local header=M.readFrameHeader(path)
                if header and header.tc and header.fps then
                    row.fingerprints[#row.fingerprints+1]={tc=header.tc,fps=header.fps,frames=count}
                end
            end
        end
    end
    return scan
end
local function hexdecode(s) return (s:gsub('%x%x',function(v) return string.char(tonumber(v,16)) end)) end
local function utf16key(s) return (s:gsub('.',function(c) return '\0'..c end)) end
local function qvalue(blob,key,expected)
    local _,last=blob:find(utf16key(key),1,true)
    if not last or be32(blob,last+1)~=expected then return nil end
    local i=last+6 -- 4-byte type and 1-byte null flag
    if expected==2 then return be32(blob,i) end
    local length=be32(blob,i)
    if not length or length>65536 or i+3+length>#blob then return nil end
    local value=blob:sub(i+4,i+3+length)
    if expected==10 then return (value:gsub('%z','')) end -- timecode ASCII only
    if expected==12 and #value>=8 then
        local d=ffi.new('double[1]');ffi.copy(d,value,8);return tonumber(d[0])
    end
end
local function quote(s) assert(not s:find('%z'));return "'"..s:gsub("'","'\\''").."'" end
local function sql(path,query)
    local pipe=assert(io.popen('/usr/bin/sqlite3 -readonly -separator "|" '..quote(path)..' '..quote(query)..' 2>/dev/null','r'),'无法读取项目库。')
    local lines={}
    for line in pipe:lines() do lines[#lines+1]=line end
    local ok=pipe:close()
    assert(ok,'项目数据库无法读取：'..path)
    return lines
end
local function list(path)
    return scoped(openAbsolute(path),function(fd)
        local out={}
        for _,name in ipairs(names(fd)) do
            local s=stat(fd,name)
            out[#out+1]={name=name,directory=kind(s)==0x4000}
        end
        return out
    end)
end
local function databases(path,out,depth)
    if depth>40 or #out>5000 then error('项目库过大，请缩小范围。',0) end
    local ok,entries=pcall(list,path)
    if not ok then return end
    for _,entry in ipairs(entries) do
        local child=path..'/'..entry.name
        if entry.name=='Project.db' and not entry.directory then out[#out+1]=child
        elseif entry.directory then databases(child,out,depth+1) end
    end
end
local function appBundlePath()
    foundation=foundation or ffi.load('/System/Library/Frameworks/Foundation.framework/Foundation',true)
    local bundle=objcCall(C.objc_getClass('NSBundle'),'mainBundle','void *(*)(void *,void *)')
    local path=objcCall(bundle,'bundlePath','void *(*)(void *,void *)')
    return ffi.string(objcCall(path,'UTF8String','const char *(*)(void *,void *)'))
end
ffi.cdef[[
unsigned long long ZSTD_getFrameContentSize(const void *, size_t);
size_t ZSTD_findFrameCompressedSize(const void *, size_t);
size_t ZSTD_decompress(void *,size_t,const void *,size_t);
]]
local zstd
local function cachePaths(blob,output,depth)
    if depth>5 then return end
    -- Resolve 21 setup serialization: field 39 is the cache files location.
    local start=1
    while true do
        local i=blob:find('\186\2',start,true)
        if not i then break end
        start=i+2
        local p,n,shift=i+2,0,0
        while p<=#blob and shift<=28 do
            local b=blob:byte(p);p=p+1;n=n+bit.lshift(bit.band(b,127),shift)
            if b<128 then break end
            shift=shift+7
        end
        local value=blob:sub(p,p+n-1)
        if n>1 and n<4096 and #value==n and value:sub(1,1)=='/' and not value:find('[%z\1-\31]') then output[value:gsub('/+$','')]=true end
    end
    if zstd==nil then
        local ok,lib=pcall(ffi.load,appBundlePath()..'/Contents/Libraries/libzstd.1.dylib')
        zstd=ok and lib or false
    end
    if not zstd then return end
    local pos=1
    while true do
        local i=blob:find('\40\181\47\253',pos,true)
        if not i then break end
        pos=i+4
        local source=blob:sub(i)
        local length=tonumber(zstd.ZSTD_findFrameCompressedSize(source,#source))
        if length<=#source then
            local size=tonumber(zstd.ZSTD_getFrameContentSize(source,length))
            if size>0 and size<16*1024*1024 then
                local data=ffi.new('char[?]',size)
                local n=tonumber(zstd.ZSTD_decompress(data,size,source,length))
                if n<=size then cachePaths(ffi.string(data,n),output,depth+1) end
            end
        end
    end
end
function M.catalog(app,configPath)
    local projects,paths,errors={}, {}, {}
    local taskUser=os.getenv('HOME')
    local config=io.open(configPath or ((taskUser or '')..'/Library/Preferences/Blackmagic Design/DaVinci Resolve/dblist.conf'),'rb')
    if config then
        for line in config:lines() do
            local name,root=line:match('^([^:]+):(/.*):[^:]*:[^:]*:[^:]*:DISK%s*$')
            if root then
                local userRoot=root..'/Resolve Projects/Users'
                local ok,users=pcall(list,userRoot)
                if ok then for _,user in ipairs(users) do
                    if user.directory then
                        local found={};databases(userRoot..'/'..user.name..'/Projects',found,0)
                        for _,path in ipairs(found) do paths[#paths+1]={path=path,library=name} end
                    end
                end else errors[#errors+1]='项目库离线或不可读：'..name end
            end
        end
        config:close()
    end
    local roots={}
    for _,entry in ipairs(paths) do
        local ok,project=pcall(function()
            local header=sql(entry.path,'SELECT hex(SM_Project_id),hex(ProjectName) FROM SM_Project LIMIT 1;')[1]
            assert(header,'缺少项目信息。')
            local id,name=header:match('^(%x+)|(%x+)$')
            assert(id and name,'项目信息格式不支持。')
            local p={id=hexdecode(id),name=hexdecode(name),library=entry.library,clips={}}
            for _,line in ipairs(sql(entry.path,'SELECT hex(m.Name),hex(v.Time) FROM BtVideoInfo v JOIN Sm2MpMedia m ON m.Video=v.BtVideoInfo_id;')) do
                local n,t=line:match('^(%x*)|(%x+)$')
                if n and t then
                    local raw=hexdecode(t)
                    local tc,frames,fps=qvalue(raw,'Timecode',10),qvalue(raw,'NumFrames',2),qvalue(raw,'FrameRate',12)
                    if tc and frames and fps then p.clips[#p.clips+1]={name=hexdecode(n),tc=tc,frames=frames,fps=fps} end
                end
            end
            for _,raw in ipairs(sql(entry.path,'SELECT hex(FieldsBlob) FROM SM_Config LIMIT 1;')) do
                if raw:match('^%x+$') then cachePaths(hexdecode(raw),roots,0) end
            end
            return p
        end)
        if ok then projects[#projects+1]=project else errors[#errors+1]='无法索引：'..entry.path end
    end
    -- Replace saved metadata for the active project with current live API values.
    local active=assert(app:GetProjectManager():GetCurrentProject(),'请先打开项目。')
    local p={id=active:GetUniqueId(),name=active:GetName(),library='当前项目',clips={},current=true}
    local function visit(folder,depth)
        assert(depth<=100,'媒体池层级过深。')
        for _,clip in ipairs(folder:GetClipList() or {}) do
            local props=clip:GetClipProperty()
            local frames,fps=tonumber(props.Frames),tonumber(props.FPS)
            if frames and fps then p.clips[#p.clips+1]={name=clip:GetName(),tc=props['Start TC'],frames=frames,fps=fps} end
        end
        for _,child in ipairs(folder:GetSubFolderList() or {}) do visit(child,depth+1) end
    end
    visit(active:GetMediaPool():GetRootFolder(),0)
    for i=#projects,1,-1 do if projects[i].id==p.id then table.remove(projects,i) end end
    table.insert(projects,1,p)
    roots[M.cacheFromSettings(active:GetSetting())]=true
    return {projects=projects,roots=roots,errors=errors,current=p}
end
function M.associate(scan,catalog)
    M.fingerprint(scan)
    for _,row in ipairs(scan.rows) do
        row.matches={}
        for _,project in ipairs(catalog.projects) do
            local matching={}
            for _,clip in ipairs(project.clips) do
                for _,fp in ipairs(row.fingerprints) do
                    if clip.frames==fp.frames and math.abs(clip.fps-fp.fps)<0.001
                        and tcFrames(clip.tc,clip.fps)==tcFrames(fp.tc,fp.fps) then
                        matching[#matching+1]=clip.name;break
                    end
                end
            end
            if #matching>0 then row.matches[#row.matches+1]={project=project,names=matching} end
        end
    end
    return scan
end

if moduleMode then return M end

local function main()
    local app=rawget(_G,'resolve') or bmd.scriptapp('Resolve')
    local manager=assert(app:GetProjectManager(),'无法连接 Resolve。')
    local project=assert(manager:GetCurrentProject(),'请先打开项目。')
    local projectID=project:GetUniqueId()
    local fusion=app:Fusion()
    local ui=fusion.UIManager
    for _,existing in pairs(ui:FindWindows('DaFenQiProjectManagerV02') or {}) do
        if existing.Visible then existing:Raise();return end
    end
    local disp=bmd.UIDispatcher(ui)
    -- Store only coordinates as plain data; never execute a preferences file.
    local geometry={100,100,760,680}
    local prefsDir=(os.getenv('HOME') or '')..'/Library/Application Support/DaFenQi'
    local positionPath=prefsDir..'/window-position.txt'
    local function validPosition(x,y)
        return x and y and x==x and y==y and math.abs(x)<=65536 and math.abs(y)<=65536
    end
    pcall(function()
        if not os.getenv('HOME') then return end
        local file=io.open(positionPath,'r')
        if not file then return end
        local text=file:read(128) or '';file:close()
        local x,y=text:match('^%s*([+-]?%d+)%s+([+-]?%d+)%s*$')
        x,y=tonumber(x),tonumber(y)
        if validPosition(x,y) then geometry[1],geometry[2]=x,y end
    end)
    local theme=[[
        QWidget { background-color: #191f2c; color: #edf3ff; font-size: 13px; }
        QDialog, QMainWindow { background: qlineargradient(x1:0, y1:0, x2:1, y2:1,
            stop:0 #2b3c57, stop:0.55 #222a3a, stop:1 #171c28); }
        QLabel { background: transparent; border: none; }
        QPushButton { background: qlineargradient(x1:0, y1:0, x2:0, y2:1, stop:0 #394860, stop:1 #2a3549);
            border: 1px solid #4b5d79; border-radius: 10px; padding: 6px 12px; min-height: 16px; }
        QPushButton:hover { border-color: #88a4d2; }
        QPushButton:pressed { background: #222c40; }
        QPushButton:disabled { color: #8290a7; background: #263042; border-color: #3d4b62; }
        QPushButton#DFScan { background: qlineargradient(x1:0, y1:0, x2:0, y2:1, stop:0 #5188e9, stop:1 #325fc1);
            color: #fff; border-color: #6a9af1; border-radius: 12px; font-weight: bold; }
        QPushButton#DFScan:hover { background: #5687e0; }
        QPushButton#DFScan:disabled { background: #303e57; color: #8290a7; border-color: #4b5c77; }
        QPushButton#DFCurrent:enabled, QPushButton#DFConfirm { background: #513745; border-color: #956073; color: #ffdae4; }
        QPushButton#DFCurrent:hover, QPushButton#DFConfirm:hover { background: #694654; }
        QTreeWidget { background: #222c3e; alternate-background-color: #29354a;
            border: 1px solid #465b79; border-radius: 11px; padding: 4px;
            selection-background-color: #395b94; selection-color: #fff; }
        QTreeWidget::item { min-height: 23px; padding: 2px 7px; }
        QHeaderView::section { background: #33435c; color: #d3e0f5;
            border: none; border-bottom: 1px solid #4e607c; padding: 6px 7px; font-weight: bold; }
        QCheckBox { spacing: 9px; padding: 3px 0px; color: #c5d4e9; }
        QCheckBox::indicator { width: 17px; height: 17px; }
        QTextEdit { background: #222c3e; border: 1px solid #465b79;
            border-radius: 10px; padding: 10px; selection-background-color: #395b94; }
        QScrollBar:horizontal { background: #222c3e; border: none; height: 10px; margin: 0; }
        QScrollBar:vertical { background: #222c3e; border: none; width: 10px; margin: 0; }
        QScrollBar::handle:horizontal { background: #536c94; border-radius: 4px; min-width: 26px; }
        QScrollBar::handle:vertical { background: #536c94; border-radius: 4px; min-height: 26px; }
        QScrollBar::handle:hover { background: #7592bc; }
        QScrollBar::add-line, QScrollBar::sub-line {
            background: transparent; border: none; width: 0; height: 0; }
        QScrollBar::add-page, QScrollBar::sub-page { background: transparent; }
    ]]
    local function metric(title,value)
        return '<span style="font-size:12px;color:#a6b1c5">'..title..'</span>&nbsp;&nbsp; '..
            '<span style="font-size:20px;font-weight:600;color:#f0f4ff">'..value..'</span>'
    end
    local cardStyle='QLabel { background: qlineargradient(x1:0, y1:0, x2:1, y2:1, stop:0 #35455f, stop:1 #29364c); border: 1px solid #4d6080; border-radius: 11px; padding: 8px 14px; }'
    local win=disp:AddWindow({ID='DaFenQiProjectManagerV02',WindowTitle='DaFenQi · 优化媒体检测',
        Geometry=geometry,MinimumSize={720,560},StyleSheet=theme},ui:VGroup{Spacing=8,Weight=1,
        ui:VGroup{Weight=0,Spacing=4,
            ui:Label{Text='优化媒体检测',StyleSheet='font-size: 22px; font-weight: bold;'},
            ui:Label{Text='当前项目：'..project:GetName(),TextFormat='PlainText',
                StyleSheet='color: #adb8ca; font-size: 13px;'}},
        ui:HGroup{Weight=0,Spacing=12,
            ui:Label{ID='DFProjectsStat',Text=metric('已索引项目','—'),StyleSheet=cardStyle,MinimumSize={0,48},MaximumSize={16777215,56}},
            ui:Label{ID='DFGroupsStat',Text=metric('优化媒体分组','—'),StyleSheet=cardStyle,MinimumSize={0,48},MaximumSize={16777215,56}},
            ui:Label{ID='DFBytesStat',Text=metric('占用空间 · 共用分组去重','—'),StyleSheet=cardStyle,MinimumSize={0,48},MaximumSize={16777215,56}}},
        ui:HGroup{Weight=0,Spacing=8,
            ui:Button{ID='DFScan',Text='扫描所有项目',Weight=0,MinimumSize={145,32}},
            ui:Label{Text='自动读取本地项目库与缓存位置',StyleSheet='color: #929fb4;'},
            ui:Button{ID='DFLocate',Text='在 Finder 中查看',Weight=0},
            ui:Button{ID='DFCopy',Text='复制路径',Weight=0}},
        -- Keep the hint compact and the list permanently in the layout. Some
        -- Resolve builds retain the stretch space of hidden expanding labels.
        ui:Label{ID='DFEmpty',Text='点击「扫描所有项目」载入项目列表。',Weight=0,MaximumSize={16777215,26},StyleSheet='color: #96a6bf;'},
        ui:Tree{ID='DFList',ColumnCount=4,Weight=1,MinimumSize={0,220},RootIsDecorated=true,AlternatingRowColors=true,SelectionMode='ExtendedSelection'},
        ui:Label{ID='DFStatus',Text='尚未扫描 · 清理操作只将优化媒体移到废纸篓。',WordWrap=true,Weight=0,StyleSheet='color: #a9b6cc;'},
        ui:CheckBox{ID='DFShared',Checked=false,Text='我已核对匹配结果，理解共享优化媒体移走后，相关项目可能需要重新生成。',Weight=0},
        ui:HGroup{Weight=0,Spacing=8,
            ui:Button{ID='DFCurrent',Text='清理当前项目…',Enabled=false},
            ui:Button{ID='DFSelected',Text='清理所选…',Enabled=false},
            ui:Button{ID='DFAll',Text='清理全部项目…',Enabled=false},
            ui:Button{ID='DFClose',Text='关闭',Weight=0,MinimumSize={90,30}}}
    })
    local items=win:GetItems()
    local state=nil
    local bindings={}
    local function enable()
        local ready=items.DFShared.Checked and state~=nil
        items.DFCurrent.Enabled=ready;items.DFAll.Enabled=ready;items.DFSelected.Enabled=ready
    end
    local function groupPath(group) return group.scan.cache..'/OptimizedMedia/'..group.row.id end
    local function setupHeader()
        local header=items.DFList:NewItem()
        for col,text in ipairs({'项目 / 素材','优化媒体数量','占用空间','位置'}) do header.Text[col-1]=text end
        items.DFList:SetHeaderItem(header)
        items.DFList.ColumnWidth[0]=280;items.DFList.ColumnWidth[1]=125;items.DFList.ColumnWidth[2]=100;items.DFList.ColumnWidth[3]=330
    end
    setupHeader()
    local function updateTree()
        local byProject,unknown={},{}
        for _,group in ipairs(state.groups) do
            local seen={}
            for _,match in ipairs(group.row.matches) do
                local id=match.project.id
                if not seen[id] then
                    seen[id]=true
                    local entry=byProject[id]
                    if not entry then
                        entry={groups={},labels={},total=0}
                        byProject[id]=entry
                    end
                    entry.groups[#entry.groups+1]=group
                    entry.labels[group.key]=table.concat(match.names,' / ')
                    entry.total=entry.total+group.row.allocated
                end
            end
            if not next(seen) then unknown[#unknown+1]=group end
        end
        local function addGroup(parent,group,names)
            local row=group.row
            local child=items.DFList:NewItem()
            child.Text[0]=names or row.id;child.Text[1]=tostring(row.count)..' 帧文件';child.Text[2]=M.size(row.allocated)
            child.Text[3]=groupPath(group);child.ToolTip[3]=child.Text[3]
            parent:AddChild(child);bindings[#bindings+1]={item=child,groups={group}}
        end
        for _,p in ipairs(state.catalog.projects) do
            local entry=byProject[p.id] or {groups={},labels={},total=0}
            local groups=entry.groups
            local parent=items.DFList:NewItem()
            parent.Text[0]=(p.current and '● 当前：' or '')..p.name
            parent.Text[1]=tostring(#groups)..' 个分组';parent.Text[2]=M.size(entry.total)
            parent.Text[3]=p.library
            parent.Expanded=p.current or #groups>0
            items.DFList:AddTopLevelItem(parent);bindings[#bindings+1]={item=parent,groups=groups}
            for _,group in ipairs(groups) do
                addGroup(parent,group,entry.labels[group.key])
            end
        end
        if #unknown>0 then
            local parent=items.DFList:NewItem();parent.Text[0]='未确认归属';parent.Text[1]=#unknown..' 个分组';parent.Expanded=true
            items.DFList:AddTopLevelItem(parent);bindings[#bindings+1]={item=parent,groups=unknown}
            for _,group in ipairs(unknown) do addGroup(parent,group,nil) end
        end
    end
    local function refresh()
        state=nil;bindings={};items.DFList:Clear();enable()
        items.DFEmpty.Text='正在读取项目库和缓存位置，请稍候…'
        items.DFScan.Enabled=false;items.DFScan.Text='正在扫描…'
        items.DFProjectsStat.Text=metric('已索引项目','—');items.DFGroupsStat.Text=metric('优化媒体分组','—')
        items.DFBytesStat.Text=metric('占用空间 · 共用分组去重','—')
        items.DFStatus.Text='正在读取项目库并检查优化媒体，请稍候…'
        local ok,result=pcall(function()
            local catalog=M.catalog(app)
            local value={catalog=catalog,scans={},groups={},errors={},bytes=0,files=0}
            for cache in pairs(catalog.roots) do
                local good,scan=pcall(function() return M.associate(M.scan(cache),catalog) end)
                if good then
                    value.scans[#value.scans+1]=scan
                    for _,row in ipairs(scan.rows) do
                        local group={scan=scan,row=row,key=cache..'/'..row.id}
                        value.groups[#value.groups+1]=group;value.bytes=value.bytes+row.allocated;value.files=value.files+row.count
                    end
                    for _,rejected in ipairs(scan.rejected) do value.errors[#value.errors+1]=cache..'/OptimizedMedia/'..rejected.id..'：已跳过不支持的结构。' end
                else value.errors[#value.errors+1]='缓存位置离线或不可读：'..cache end
            end
            for _,err in ipairs(catalog.errors) do value.errors[#value.errors+1]=err end
            return value
        end)
        items.DFScan.Enabled=true;items.DFScan.Text='重新扫描'
        if not ok then
            items.DFEmpty.Text='扫描未完成，请检查下方错误信息后重试。'
            items.DFStatus.Text='扫描失败：'..tostring(result);return
        end
        state=result;updateTree();enable()
        items.DFProjectsStat.Text=metric('已索引项目',tostring(#state.catalog.projects))
        items.DFGroupsStat.Text=metric('优化媒体分组',tostring(#state.groups))
        items.DFBytesStat.Text=metric('占用空间 · 共用分组去重',M.size(state.bytes))
        items.DFEmpty.Text='项目列表 · '..#state.catalog.projects..' 个项目 · 可展开项目查看素材，按住 Command 多选。'
        items.DFStatus.Text=string.format('已索引 %d 个项目；发现 %d 个优化媒体分组、%d 个帧文件，占用 %s。共享分组在总量中只计算一次。%s',#state.catalog.projects,#state.groups,state.files,M.size(state.bytes),#state.errors>0 and ('\n部分位置无法读取或已跳过：'..#state.errors..' 处；结果不完整。') or '')
    end
    local function selectedGroups()
        local groups,seen={},{}
        for _,binding in ipairs(bindings) do
            if binding.item.Selected then for _,group in ipairs(binding.groups) do
                if not seen[group.key] then groups[#groups+1]=group;seen[group.key]=true end
            end end
        end
        return groups
    end
    local function pathsForSelection()
        local paths,seen={},{}
        for _,group in ipairs(selectedGroups()) do paths[#paths+1]=groupPath(group);seen[groupPath(group)]=true end
        if #paths==0 then
            if state then for _,scan in ipairs(state.scans) do
                if not scan.absent then
                    local path=scan.cache..'/OptimizedMedia'
                    if not seen[path] then paths[#paths+1]=path;seen[path]=true end
                end
            end end
            if #paths==0 then paths[1]=M.cacheFromSettings(manager:GetCurrentProject():GetSetting()) end
        end
        return paths
    end
    local function move(groups,title)
        if not state or not items.DFShared.Checked then return end
        if #groups==0 then items.DFStatus.Text='此范围没有匹配到可清理的优化媒体。';return end
        local current=manager:GetCurrentProject()
        if not current or current:GetUniqueId()~=projectID then items.DFStatus.Text='项目已切换，请关闭窗口重新运行。';return end
        local bytes,preview=0,{}
        for _,group in ipairs(groups) do
            bytes=bytes+group.row.allocated
            local labels={}
            for _,match in ipairs(group.row.matches) do labels[#labels+1]=match.project.name..'：'..table.concat(match.names,' / ') end
            preview[#preview+1]=(#labels>0 and table.concat(labels,'；') or '未确认归属')..'\n'..groupPath(group)
        end
        local confirm=disp:AddWindow({ID='DaFenQiProjectConfirmV02',WindowTitle=title..' · 移到废纸篓',Geometry={180,180,900,520},StyleSheet=theme},ui:VGroup{Spacing=14,
            ui:Label{Text='确认移到废纸篓',StyleSheet='font-size: 22px; font-weight: bold;',Weight=0},
            ui:Label{Text='已选择 '..#groups..' 个分组 · '..M.size(bytes)..' · 可从废纸篓恢复',Weight=0},
            ui:TextEdit{ReadOnly=true,PlainText=table.concat(preview,'\n\n')},
            ui:Label{Text='项目归属来自起始时间码、帧数和帧率匹配，不是 Resolve 的直接路径映射。请核对清单；共享项目可能同时受影响。清空废纸篓前不会释放这些空间。',WordWrap=true,Weight=0},
            ui:HGroup{Weight=0,ui:Button{ID='DFCancel',Text='取消'},ui:Button{ID='DFConfirm',Text='移到废纸篓'}}
        })
        local accepted=false
        function confirm.On.DFCancel.Clicked(ev) disp:ExitLoop() end
        function confirm.On.DaFenQiProjectConfirmV02.Close(ev) disp:ExitLoop() end
        function confirm.On.DFConfirm.Clicked(ev) accepted=true;disp:ExitLoop() end
        confirm:Show();disp:RunLoop();confirm:Hide()
        if not accepted then return end
        current=manager:GetCurrentProject()
        if not current or current:GetUniqueId()~=projectID then items.DFStatus.Text='项目已切换，未执行移动。';return end
        local batches={}
        for _,group in ipairs(groups) do
            local batch=batches[group.scan.cache]
            if not batch then batch={scan=group.scan,ids={}};batches[group.scan.cache]=batch end
            batch.ids[#batch.ids+1]=group.row.id
        end
        local count,failures,destinations=0,{},{}
        for _,batch in pairs(batches) do
            local ok,result=pcall(M.moveSelected,batch.scan,batch.ids,true)
            if ok then
                count=count+result.moved
                for _,err in ipairs(result.errors) do failures[#failures+1]=err end
                for _,d in ipairs(result.destinations) do destinations[#destinations+1]=d.destination end
            else failures[#failures+1]=tostring(result) end
        end
        refresh()
        items.DFStatus.Text='已将 '..count..' 个分组移到废纸篓，可恢复；未清空废纸篓。'..(#failures>0 and ('\n部分移动失败：'..table.concat(failures,'\n')) or '')
        if #destinations>0 then print('DaFenQi 废纸篓位置：\n'..table.concat(destinations,'\n')) end
    end
    function win.On.DFScan.Clicked(ev) refresh() end
    function win.On.DFShared.Clicked(ev) enable() end
    function win.On.DFLocate.Clicked(ev)
        for _,path in ipairs(pathsForSelection()) do os.execute('/usr/bin/open -R '..quote(path)) end
    end
    function win.On.DFCopy.Clicked(ev)
        local pipe=io.popen('/usr/bin/pbcopy','w')
        if pipe then pipe:write(table.concat(pathsForSelection(),'\n'));pipe:close();items.DFStatus.Text='完整路径已复制。' end
    end
    function win.On.DFCurrent.Clicked(ev)
        if not state then return end
        local groups={}
        for _,group in ipairs(state.groups) do
            for _,match in ipairs(group.row.matches) do if match.project.id==projectID then groups[#groups+1]=group;break end end
        end
        move(groups,'清理当前项目')
    end
    function win.On.DFAll.Clicked(ev) if state then move(state.groups,'清理全部项目（所有已扫描缓存位置）') end end
    function win.On.DFSelected.Clicked(ev) move(selectedGroups(),'清理所选项目 / 素材') end
    local function closeWindow()
        local ok,err=pcall(function()
            if not os.getenv('HOME') then return end
            local g=win.Geometry
            local x,y=tonumber(g and g[1]),tonumber(g and g[2])
            assert(validPosition(x,y),'无法读取窗口坐标。')
            os.execute('/bin/mkdir -p '..quote(prefsDir))
            local temp=positionPath..'.tmp'
            local file=assert(io.open(temp,'w'),'无法保存窗口位置。')
            local written,writeErr=file:write(string.format('%d %d\n',math.floor(x),math.floor(y)))
            local closed,closeErr=file:close()
            if not written or not closed then os.remove(temp);error(writeErr or closeErr or '写入位置失败。') end
            local renamed,renameErr=os.rename(temp,positionPath)
            if not renamed then os.remove(temp);error(renameErr) end
        end)
        if not ok then print('DaFenQi：窗口位置未保存：'..tostring(err)) end
        win:Hide();disp:ExitLoop()
    end
    function win.On.DFClose.Clicked(ev) closeWindow() end
    function win.On.DaFenQiProjectManagerV02.Close(ev) closeWindow() end
    win:Show();disp:RunLoop();win:Hide()
end
local ok,err=pcall(main)
if not ok then print('DaFenQi：'..tostring(err)) end
