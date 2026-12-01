local M=assert(loadfile('plugins/optimized-media/优化媒体检测.lua'))('DaFenQiCore')
local root=assert(os.getenv('DAFENQI_TEST_ROOT'))
local active={}
function active:GetUniqueId() return 'active-id' end
function active:GetName() return '当前未保存标题' end
function active:GetSetting() return {perfCacheClipsLocation=root..'/cache'} end
local clip={}
function clip:GetName() return '实时素材.mov' end
function clip:GetClipProperty() return {Frames='2',FPS=25,['Start TC']='01:00:00:00'} end
function active:GetMediaPool()
 return {GetRootFolder=function() return {GetClipList=function() return {clip} end,GetSubFolderList=function() return {} end} end}
end
local app={GetProjectManager=function() return {GetCurrentProject=function() return active end} end}
local catalog=M.catalog(app,root..'/dblist.conf')
assert(#catalog.projects==3 and #catalog.errors==0)
assert(catalog.current.name=='当前未保存标题')
assert(catalog.current.clips[1].name=='实时素材.mov')
assert(catalog.roots[root..'/cache'])
local scan=M.associate(M.scan(root..'/cache'),catalog)
assert(#scan.rows==3)
assert(#scan.rows[1].matches==2)
assert(#scan.rows[2].matches==1 and scan.rows[2].matches[1].project.name=='其他项目')
assert(#scan.rows[3].matches==0) -- partial sequence stays unassigned
local paths={}
for _,r in ipairs(scan.rows) do for _,match in ipairs(r.matches) do
 paths[#paths+1]=r.id..':'..match.project.name
end end
print('PASS: automatic local library discovery, Unicode and quote paths, saved project metadata, live active-project refresh, shared matches and unassigned partial media')
