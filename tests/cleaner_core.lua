local M=assert(loadfile('plugins/optimized-media/优化媒体检测.lua'))('DaFenQiCore')
local base=assert(os.getenv('DAFENQI_TEST_ROOT'))
assert(base:match('/tests/DaFenQi%-cleaner%-[^/]+$'), 'Test root must be a disposable fixture directory')
local A=string.rep('a',32)
local B=string.rep('b',32)
local C=string.rep('c',32)
local function expectError(fn)
    local ok=pcall(fn);assert(not ok,'Expected refusal')
end
assert(M.cacheFromSettings({perfCacheClipsLocation='/test/cache/',cacheDir='/old'})=='/test/cache')
assert(M.cacheFromSettings({cacheDir='/legacy'})=='/legacy')
expectError(function() M.cacheFromSettings({}) end)
local scan=M.scan(base .. '/cache')
assert(#scan.rows==2 and #scan.rejected==4)
assert(scan.rows[1].id==A and scan.rows[1].count==2)
assert(scan.rows[2].id==B and scan.rows[2].count==1)
expectError(function() M.moveSelected(scan,{A},false) end)
expectError(function() M.moveSelected(scan,{'../source.mov'},true) end)
expectError(function() M.moveSelected(scan,{A,A},true) end)
-- Replacing an individual frame after scan refuses the entire selection.
local path=base .. '/cache/OptimizedMedia/' .. B .. '/' .. C .. '/0000000001.dvcc'
local f=assert(io.open(path,'ab'));f:write('changed');f:close()
expectError(function() M.moveSelected(scan,{A,B},true) end)
assert(io.open(base .. '/cache/OptimizedMedia/' .. A .. '/' .. C .. '/0000000001.dvcc','rb'))
scan=M.scan(base .. '/cache')
local function trash(path)
 local target=base..'/trash/'..path:match('([^/]+)$')
 assert(os.rename(path,target));return target
end
local result=M.moveSelected(scan,{A},true,trash)
assert(result.moved==1 and result.files==2 and #result.errors==0)
assert(#M.scan(base .. '/cache').rows==1)
-- A symlink at the cache or optimized root is never followed.
expectError(function() M.scan(base .. '/cache-link') end)
expectError(function() M.scan(base .. '/linked-optimized') end)
-- A replaced OptimizedMedia directory invalidates the previous snapshot.
local old=M.scan(base .. '/replace-root')
assert(os.rename(base .. '/replace-root/OptimizedMedia',base .. '/replace-root/old'))
assert(os.rename(base .. '/replace-root/new',base .. '/replace-root/OptimizedMedia'))
expectError(function() M.moveSelected(old,{A},true) end)
-- A replaced group invalidates its snapshot.
local oldGroup=M.scan(base .. '/replace-group')
local root=base .. '/replace-group/OptimizedMedia/'
assert(os.rename(root .. A,root .. 'old'))
assert(os.rename(root .. B,root .. A))
expectError(function() M.moveSelected(oldGroup,{A},true) end)
assert(M.scan(base .. '/empty').absent)
print('PASS: selection, scoped Trash move, complete preflight, changing media, symlinks, hardlinks, unknown files, replaced directories and setting compatibility')
