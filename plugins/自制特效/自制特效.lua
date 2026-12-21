-- DaFenQi Plugin Version: 1.0.5
-- Opens a status / help dialog. The effect itself is applied in Edit.
local app = fusion or fu or (resolve and resolve:Fusion())
if not app then
    print("请在达芬奇中运行自制特效。")
    return
end
local registered = app:GetRegAttrs("Fuse.ApricotInk")
local path = app:MapPath("UserPaths:Templates/Edit/Effects/SEN/文字渐变.setting")
local file = path and io.open(path, "rb")
local template = file and file:read("*a") or ""
if file then file:close() end
local status = "节点与模板已就绪。"
if not registered then
    status = "节点未加载。请先保存工作，再重启达芬奇。"
elseif not template:find("InkRows = Fuse.ApricotInk", 1, true) or not template:find("GradientWidth", 1, true) then
    status = "模板缺失或版本不符，请用插件管理器重新安装。"
end
local help = status .. "\n\n剪辑页 → 效果库 → 工具箱 → 特效 → SEN，搜索「文字渐变」。\n" ..
    "把效果拖到透明文字片段上，在控制面板最上方点顶部颜色和底部颜色选色。\n用渐变位置移动中心，渐变羽化可调到 3 倍字高。\n" ..
    "若多行文字被识别为一行，请提高分行灵敏度。单行误分时可关闭自动分行。\n重置前请保存工程。个别情况下达芬奇重建 Fusion 合成时会无响应。"
print(help)
local ui = app.UIManager
if not (ui and bmd and bmd.UIDispatcher) then return end
local disp = bmd.UIDispatcher(ui)
local win = disp:AddWindow({ ID="ApricotHelp", WindowTitle="自制特效 · SEN", Geometry={300,250,500,235} },
    ui:VGroup{ ui:Label{ Text=help, WordWrap=true }, ui:Button{ ID="Done", Text="知道了" } })
function win.On.Done.Clicked() disp:ExitLoop() end
function win.On.ApricotHelp.Close() disp:ExitLoop() end
win:Show()
disp:RunLoop()
win:Hide()
