--[[
    VOID HUB | LAB / BOUNDARY EDITION — v2
    Correções:
      1. BUG do voo: findActiveMapAndContainer() retorna map, não container.
         Adicionado findCoinContainer() e usado no lugar correto.
      2. Checkbox "Auto Reset ao encher bolsa" na aba Farm.
         Ligado: reseta personagem ao atingir MAX_COINS.
         Desligado: para o farm no limite.
]]

--// Cleanup
local function getEnv()
    if type(getgenv) == "function" then
        local ok, env = pcall(getgenv)
        if ok and type(env) == "table" then return env end
    end
    return _G
end
local ENV = getEnv()
if type(ENV.VOID_HUB) == "table" and type(ENV.VOID_HUB.stop) == "function" then
    pcall(ENV.VOID_HUB.stop)
end
for _, k in ipairs({"_VOID_HUB_GUI", "_VOID_HUB_TOAST"}) do
    local old = ENV[k]
    if old then pcall(function() old:Destroy() end) end
    ENV[k] = nil
end

--// Services
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local VirtualUser = game:GetService("VirtualUser")

local LocalPlayer = Players.LocalPlayer
while not LocalPlayer do task.wait(0.1); LocalPlayer = Players.LocalPlayer end
local PlayerGui = LocalPlayer:WaitForChild("PlayerGui")

--// Config fronteira
local DEFAULTS = {
    BASE_SPEED   = 54,
    SPEED_VAR    = 0.15,
    TOUCH_RADIUS = 7.8,
    JITTER       = 1.8,
    LIFT         = -3.8,
    MAX_TP_DIST  = 280,
    POST_DELAY   = 0.18,
    LOOP_DELAY   = 0.05,
    MAX_COINS    = 40,
    AUTO_RESET   = true,
    ANTI_AFK     = true,
    KEYBIND      = Enum.KeyCode.RightShift,
}

local CONFIG = {}
for k, v in pairs(DEFAULTS) do CONFIG[k] = v end
if type(ENV.VOID_HUB_CONFIG) == "table" then
    for k, v in pairs(ENV.VOID_HUB_CONFIG) do
        if DEFAULTS[k] ~= nil and type(v) == type(DEFAULTS[k]) then
            CONFIG[k] = v
        end
    end
end

local state = {
    running = false, busy = false, status = "Idle",
    bag = 0, localBag = 0, hasBagUI = false,
    floatPart = nil, floatSync = nil, floatActive = false,
    activeTween = nil, cooldown = {}, currentContainer = nil,
    lastReset = 0, stats = { coins = 0, resets = 0 },
}

local function getChar() return LocalPlayer.Character end
local function getRoot()
    local c = getChar()
    return c and (c:FindFirstChild("HumanoidRootPart") or c:FindFirstChild("Torso"))
end
local function getHumanoid()
    local c = getChar()
    return c and c:FindFirstChildOfClass("Humanoid")
end

--// AFK
local afkConn
local function startAfk()
    if afkConn or not CONFIG.ANTI_AFK then return end
    pcall(function()
        afkConn = LocalPlayer.Idled:Connect(function()
            pcall(function()
                VirtualUser:CaptureController()
                VirtualUser:ClickButton2(Vector2.new())
            end)
        end)
    end)
end
local function stopAfk()
    if afkConn then pcall(function() afkConn:Disconnect() end); afkConn = nil end
end

--// Moedas
local function isLiveCoin(o)
    return o and o.Parent
        and o.Name == "Coin_Server"
        and o:IsA("BasePart")
        and o:IsDescendantOf(workspace)
        and o:FindFirstChild("TouchInterest") ~= nil
        and o:FindFirstChild("CoinVisual") ~= nil
end

local function getLiveCoins(container)
    local r = {}
    if not container or not container.Parent then return r end
    for _, o in ipairs(container:GetChildren()) do
        if isLiveCoin(o) then r[#r + 1] = o end
    end
    return r
end

local function findActiveMapAndContainer()
    local bestMap, bestContainer, bestCoins = nil, nil, {}
    for _, m in ipairs(workspace:GetChildren()) do
        if m:IsA("Model") and m.Name ~= "Lobby" then
            local sp = m:FindFirstChild("Spawns")
            local cc = m:FindFirstChild("CoinContainer")
            if sp and cc then
                local coins = getLiveCoins(cc)
                if #coins > #bestCoins then
                    bestMap, bestContainer, bestCoins = m, cc, coins
                end
            end
        end
    end
    if #bestCoins == 0 then return nil, nil, {} end
    return bestMap, bestContainer, bestCoins
end

-- CORREÇÃO: pega o container (2º retorno), não o map
local function findCoinContainer()
    local _, c = findActiveMapAndContainer()
    return c
end

local function inRound()
    local _, cc = findActiveMapAndContainer()
    return cc ~= nil, cc
end

local function pickCoin(origin, maxDist)
    local _, container, coins = findActiveMapAndContainer()
    if not container then return nil, nil, nil end
    local best, bestD
    local now = os.clock()
    for _, coin in ipairs(coins) do
        local exp = state.cooldown[coin]
        if not exp or exp <= now then
            local ok, d = pcall(function() return (coin.Position - origin).Magnitude end)
            if ok and d <= (maxDist or math.huge) and (not bestD or d < bestD) then
                best, bestD = coin, d
            end
        end
    end
    return best, bestD, container
end

--// Bag
local function readBagFromUI()
    local gui = PlayerGui:FindFirstChild("MainGUI")
    if not gui then return nil end
    local best
    for _, o in ipairs(gui:GetDescendants()) do
        if o:IsA("TextLabel") or o:IsA("TextBox") then
            local txt = tostring(o.Text or "")
            local v = tonumber(txt:match("(%d+)%s*/"))
                or tonumber(txt:match("^%s*(%d+)%s*$"))
            if v and v >= 0 and v <= CONFIG.MAX_COINS + 10 then
                local p = o.Parent
                for _ = 1, 7 do
                    if not p then break end
                    local n = string.lower(p.Name)
                    if n:find("coin", 1, true) or n:find("bag", 1, true) then
                        if not best or v > best then best = v end
                        break
                    end
                    p = p.Parent
                end
            end
        end
    end
    return best
end

local coinRemoteConn
local function bindCoinRemote()
    if coinRemoteConn then pcall(function() coinRemoteConn:Disconnect() end); coinRemoteConn = nil end
    pcall(function()
        local rs = ReplicatedStorage or game:GetService("ReplicatedStorage")
        local remotes = rs:FindFirstChild("Remotes")
        local gameplay = remotes and remotes:FindFirstChild("Gameplay")
        local remote = gameplay and gameplay:FindFirstChild("CoinCollected")
        if remote and remote:IsA("RemoteEvent") then
            coinRemoteConn = remote.OnClientEvent:Connect(function(a, b)
                local amount = tonumber(b) or tonumber(a)
                if amount then
                    state.hasBagUI = true
                    state.bag = math.max(state.bag, amount)
                end
            end)
        end
    end)
end

local function refreshBag()
    local ui = readBagFromUI()
    if ui ~= nil then
        state.hasBagUI = true
        if ui > state.bag then state.bag = ui end
    end
end

local function currentBag()
    if state.hasBagUI then return state.bag end
    return state.localBag
end

--// Voo
local function setCollision(enabled)
    local c = getChar(); if not c then return end
    for _, part in ipairs(c:GetDescendants()) do
        if part:IsA("BasePart") then pcall(function() part.CanCollide = not enabled end) end
    end
end

local function destroyFloatPart()
    if state.floatPart then pcall(function() state.floatPart:Destroy() end); state.floatPart = nil end
end

local function createFloatPart()
    destroyFloatPart()
    local root = getRoot()
    if not root or not root.Parent then return nil end
    local okCF, cf = pcall(function() return root.CFrame end)
    if not okCF then return nil end
    local p = Instance.new("Part")
    p.Name = "VOID_HUB_Float"
    p.Size = Vector3.new(1, 1, 1)
    p.Transparency = 1
    p.Anchored = true
    p.CanCollide = false
    p.CanTouch = false
    p.CanQuery = false
    p.CastShadow = false
    if not pcall(function() p.CFrame = cf end) then
        pcall(function() p:Destroy() end); return nil
    end
    p.Parent = workspace
    state.floatPart = p
    return p
end

local function syncCharacterToFloat()
    if not state.floatActive then return end
    local root = getRoot()
    local fp = state.floatPart
    if not root or not root.Parent or not root:IsDescendantOf(workspace) then return end
    if not fp or not fp.Parent or not fp:IsDescendantOf(workspace) then return end
    pcall(function()
        if not state.floatActive then return end
        if not root or not root:IsDescendantOf(workspace) then return end
        if not fp or not fp:IsDescendantOf(workspace) then return end
        local cam = workspace.CurrentCamera
        local yaw = 0
        if cam then
            local look = cam.CFrame.LookVector
            yaw = math.atan2(-look.X, -look.Z)
        end
        local dest = CFrame.new(fp.Position) * CFrame.Angles(math.pi / 2, yaw, 0)
        if not root.Parent or not root:IsDescendantOf(workspace) then return end
        root.CFrame = dest
        if root.Parent and root:IsDescendantOf(workspace) then
            root.AssemblyLinearVelocity = Vector3.zero
            root.AssemblyAngularVelocity = Vector3.zero
        end
    end)
end

local function startFlight()
    if state.floatActive and state.floatPart and state.floatPart.Parent then return true end
    if not getRoot() then return false end
    state.floatActive = false
    if not createFloatPart() then return false end
    state.floatActive = true
    setCollision(true)
    local h = getHumanoid()
    if h then pcall(function() h.AutoRotate = false end) end
    if state.floatSync then pcall(function() state.floatSync:Disconnect() end); state.floatSync = nil end
    state.floatSync = RunService.Heartbeat:Connect(syncCharacterToFloat)
    return true
end

local function stopFlight()
    local t = state.activeTween
    state.activeTween = nil
    if t then pcall(function() t:Cancel() end) end
    local s = state.floatSync
    state.floatSync = nil
    if s then pcall(function() s:Disconnect() end) end
    state.floatActive = false
    local old = state.floatPart
    state.floatPart = nil
    if t then pcall(function() RunService.Heartbeat:Wait() end) end
    if old then pcall(function() old:Destroy() end) end
    setCollision(false)
    local h = getHumanoid()
    if h then pcall(function() h.PlatformStand = false; h.AutoRotate = true end) end
end

--// Coleta
local function touchCoinSafe(coin, root)
    if not coin or not coin.Parent or not root or not root.Parent then return false end
    if type(firetouchinterest) ~= "function" then
        state.status = "firetouchinterest indisponivel"
        return false
    end
    local okD, dist = pcall(function() return (root.Position - coin.Position).Magnitude end)
    if not okD or dist > CONFIG.TOUCH_RADIUS then return false end
    return pcall(function()
        firetouchinterest(root, coin, 0)
        task.wait(0.025 + math.random() * 0.03)
        firetouchinterest(root, coin, 1)
    end)
end

local function flyToCoinElaborate(coin, container)
    local root = getRoot()
    local fp = state.floatPart
    if not root or not root.Parent or not fp or not fp.Parent then return false end
    if not isLiveCoin(coin) then return false end
    -- CORREÇÃO: compara com findCoinContainer(), não com o map
    if findCoinContainer() ~= container then return false end
    local beforeBag = currentBag()
    local okP, coinPos = pcall(function() return coin.Position end)
    if not okP or not isLiveCoin(coin) then return false end

    local jr = math.min(CONFIG.JITTER, math.max(0, CONFIG.TOUCH_RADIUS - 1.0))
    local jitter = Vector3.new(
        (math.random() - 0.5) * 2 * jr,
        (math.random() - 0.5) * 1.2,
        (math.random() - 0.5) * 2 * jr
    )
    local destination = coinPos + Vector3.new(0, CONFIG.LIFT, 0) + jitter
    local okD, distance = pcall(function() return (destination - fp.Position).Magnitude end)
    if not okD or not fp.Parent then return false end

    local factor = 1.0 - (math.random() * CONFIG.SPEED_VAR)
    local speed = math.max(8, CONFIG.BASE_SPEED * factor)
    local duration = math.max(0.1, distance / speed)

    local okT, tween = pcall(function()
        return TweenService:Create(fp, TweenInfo.new(duration, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut), {
            CFrame = CFrame.new(destination)
        })
    end)
    if not okT or not tween then return false end
    state.activeTween = tween
    if not pcall(function() tween:Play() end) then state.activeTween = nil; return false end

    while state.running and state.floatActive and fp.Parent and isLiveCoin(coin) do
        local okS, ps = pcall(function() return tween.PlaybackState end)
        if not okS or ps ~= Enum.PlaybackState.Playing then break end
        task.wait(0.025)
    end

    local shouldContinue = state.running and state.floatActive and fp.Parent
        and isLiveCoin(coin) and findCoinContainer() == container
    local okS2, ps2 = pcall(function() return tween.PlaybackState end)
    if okS2 and ps2 == Enum.PlaybackState.Playing and not shouldContinue then
        pcall(function() tween:Cancel() end)
        pcall(function() RunService.Heartbeat:Wait() end)
    end
    if state.activeTween == tween then state.activeTween = nil end
    if not shouldContinue then return false end
    syncCharacterToFloat()

    task.wait(0.015 + math.random() * 0.03)
    root = getRoot()
    if not root or not root.Parent or not isLiveCoin(coin) or not fp.Parent then return false end
    touchCoinSafe(coin, root)

    local t0 = os.clock()
    local confirmed = false
    while state.running and os.clock() - t0 < 0.65 do
        refreshBag()
        if currentBag() > beforeBag or not isLiveCoin(coin) then
            confirmed = true; break
        end
        task.wait(0.04)
    end

    if not confirmed then
        state.cooldown[coin] = os.clock() + 1.5
        state.status = "Moeda sem confirmacao"
    else
        state.cooldown[coin] = nil
        state.stats.coins += 1
        if not state.hasBagUI then state.localBag += 1 end
        state.status = "Moeda confirmada"
    end

    task.wait(CONFIG.POST_DELAY * (0.85 + math.random() * 0.3))
    return confirmed
end

--// Reset
local function handleFullBag()
    if os.clock() - state.lastReset < 2 then return end
    state.lastReset = os.clock()
    state.status = "Limite atingido; reiniciando"
    stopFlight()
    task.wait(0.4)
    local h = getHumanoid()
    if h and h.Health > 0 then pcall(function() h.Health = 0 end) end
    local ok = pcall(function() LocalPlayer.CharacterAdded:Wait() end)
    if ok and state.running then
        task.wait(1.2)
        state.bag = 0
        state.localBag = 0
        state.cooldown = {}
        state.stats.resets += 1
        state.status = "Respawn concluido"
    end
end

--// Loop
local function farmStep()
    local root = getRoot()
    if not root or not root.Parent or not root:IsDescendantOf(workspace) then
        state.status = "Aguardando personagem"
        stopFlight()
        return
    end
    local active, container = inRound()
    if not active then
        state.status = "Aguardando rodada"
        if state.floatActive then stopFlight() end
        state.currentContainer = nil
        state.cooldown = {}
        state.bag = 0
        state.localBag = 0
        task.wait(0.25)
        return
    end
    if state.currentContainer ~= container then
        state.currentContainer = container
        state.cooldown = {}
        state.status = "Novo mapa"
    end
    refreshBag()
    if currentBag() >= CONFIG.MAX_COINS then
        if CONFIG.AUTO_RESET then
            handleFullBag()
        else
            state.running = false
            state.status = "Limite (Auto Reset OFF)"
        end
        return
    end
    if not state.floatActive and not startFlight() then
        state.status = "Falha ao iniciar movimento"
        task.wait(0.2)
        return
    end
    local fp = state.floatPart
    if not fp or not fp.Parent then stopFlight(); startFlight(); return end

    local coin, dist, selected = pickCoin(fp.Position, CONFIG.MAX_TP_DIST)
    if not coin then
        state.status = "Nenhuma moeda no alcance"
        task.wait(0.12)
        return
    end
    state.status = string.format("Indo ate moeda (%.0f studs)", dist or 0)
    flyToCoinElaborate(coin, selected)
end

local function farmLoop(gen)
    if state.busy then return end
    state.busy = true
    while state.running and gen == state.generation do
        local ok, err = pcall(farmStep)
        if not ok then
            state.status = "Erro: " .. tostring(err):sub(1, 60)
            task.wait(0.3)
        else
            task.wait(CONFIG.LOOP_DELAY + math.random() * 0.04)
        end
    end
    state.busy = false
    if not state.running then stopFlight(); stopAfk(); state.status = "Idle" end
end

local function stopFarm()
    state.running = false
    state.generation = (state.generation or 0) + 1
    stopFlight()
    stopAfk()
    if coinRemoteConn then pcall(function() coinRemoteConn:Disconnect() end); coinRemoteConn = nil end
    state.status = "Idle"
end

local function startFarm()
    if state.running then return end
    while state.busy do task.wait(0.03) end
    state.generation = (state.generation or 0) + 1
    local gen = state.generation
    state.running = true
    state.bag = readBagFromUI() or 0
    state.localBag = 0
    state.cooldown = {}
    if CONFIG.ANTI_AFK then startAfk() end
    bindCoinRemote()
    task.spawn(farmLoop, gen)
end

--// Limpeza respawn
local function onGone() pcall(stopFlight) end
LocalPlayer.CharacterRemoving:Connect(onGone)
LocalPlayer.CharacterAdded:Connect(function(char)
    task.wait(0.8)
    local h = char:WaitForChild("Humanoid", 5)
    if h then h.Died:Connect(onGone) end
    if state.running and inRound() then
        task.wait(0.4); startFlight()
    end
end)
if LocalPlayer.Character then
    local h = LocalPlayer.Character:FindFirstChildOfClass("Humanoid")
    if h then h.Died:Connect(onGone) end
end

--// ==================== GUI ====================
local COLORS = {
    bg      = Color3.fromRGB(12, 9, 18),
    panel   = Color3.fromRGB(22, 16, 34),
    panel2  = Color3.fromRGB(32, 23, 48),
    purple  = Color3.fromRGB(170, 98, 255),
    purpleD = Color3.fromRGB(96, 50, 158),
    white   = Color3.fromRGB(246, 242, 255),
    muted   = Color3.fromRGB(156, 145, 174),
    green   = Color3.fromRGB(98, 228, 158),
    amber   = Color3.fromRGB(255, 196, 86),
    red     = Color3.fromRGB(255, 96, 116),
    redD    = Color3.fromRGB(96, 30, 48),
}

local function mk(cls, props, parent)
    local o = Instance.new(cls)
    for k, v in pairs(props or {}) do pcall(function() o[k] = v end) end
    o.Parent = parent
    return o
end
local function round(o, r) mk("UICorner", { CornerRadius = UDim.new(0, r or 10) }, o) end
local function stroke(o, c, t)
    return mk("UIStroke", { Color = c or COLORS.purpleD, Thickness = t or 1, ApplyStrokeMode = Enum.ApplyStrokeMode.Border }, o)
end
local function lbl(parent, text, size, pos, fsize, color, bold, align)
    return mk("TextLabel", {
        BackgroundTransparency = 1, Text = text, Size = size, Position = pos,
        Font = bold and Enum.Font.GothamBold or Enum.Font.GothamMedium,
        TextSize = fsize or 13, TextColor3 = color or COLORS.white,
        TextXAlignment = align or Enum.TextXAlignment.Left,
        TextYAlignment = Enum.TextYAlignment.Center,
    }, parent)
end

local buttonBase = setmetatable({}, { __mode = "k" })
local function setBase(b, c) buttonBase[b] = c; b.BackgroundColor3 = c end
local function btn(parent, text, size, pos)
    local b = mk("TextButton", {
        Size = size, Position = pos,
        BackgroundColor3 = COLORS.panel2,
        BorderSizePixel = 0, Text = text, TextColor3 = COLORS.white,
        Font = Enum.Font.GothamBold, TextSize = 12,
        AutoButtonColor = false, Active = true, ZIndex = 2,
    }, parent)
    round(b, 8); stroke(b, COLORS.purpleD, 1)
    buttonBase[b] = COLORS.panel2
    b.MouseEnter:Connect(function()
        TweenService:Create(b, TweenInfo.new(0.1), { BackgroundColor3 = Color3.fromRGB(46, 33, 68) }):Play()
    end)
    b.MouseLeave:Connect(function()
        TweenService:Create(b, TweenInfo.new(0.1), { BackgroundColor3 = buttonBase[b] or COLORS.panel2 }):Play()
    end)
    return b
end

local function getUiParent()
    if type(gethui) == "function" then
        local ok, h = pcall(gethui)
        if ok and h then return h end
    end
    return PlayerGui
end
local UI_PARENT = getUiParent()

local gui = Instance.new("ScreenGui")
gui.Name = "VOID_HUB"
gui.ResetOnSpawn = false
gui.IgnoreGuiInset = true
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.DisplayOrder = 999999
gui.Enabled = true
local okP = pcall(function() gui.Parent = UI_PARENT end)
if not okP or not gui.Parent then gui.Parent = PlayerGui end
ENV._VOID_HUB_GUI = gui

local toastGui = Instance.new("ScreenGui")
toastGui.Name = "VOID_HUB_Toast"
toastGui.ResetOnSpawn = false
toastGui.IgnoreGuiInset = true
toastGui.DisplayOrder = 1000000
local okT = pcall(function() toastGui.Parent = UI_PARENT end)
if not okT or not toastGui.Parent then toastGui.Parent = PlayerGui end
ENV._VOID_HUB_TOAST = toastGui

local toastSerial = 0
local function toast(text, color)
    toastSerial += 1
    local row = (toastSerial - 1) % 5
    local msg = tostring(text)
    local width = math.clamp(80 + #msg * 6, 210, 340)
    local fr = mk("Frame", {
        Size = UDim2.fromOffset(width, 34),
        Position = UDim2.new(1, 30, 0, 20 + row * 42),
        AnchorPoint = Vector2.new(1, 0),
        BackgroundColor3 = COLORS.panel,
        BorderSizePixel = 0, Active = false,
    }, toastGui)
    round(fr, 8); stroke(fr, color or COLORS.purple, 1)
    mk("Frame", {
        Size = UDim2.new(0, 4, 1, -10), Position = UDim2.fromOffset(6, 5),
        BackgroundColor3 = color or COLORS.purple, BorderSizePixel = 0,
    }, fr)
    local tl = lbl(fr, msg, UDim2.new(1, -24, 1, 0), UDim2.fromOffset(18, 0), 11, COLORS.white, true)
    tl.TextWrapped = true
    TweenService:Create(fr, TweenInfo.new(0.22, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
        Position = UDim2.new(1, -16, 0, 20 + row * 42),
    }):Play()
    task.delay(2.5, function()
        if not fr.Parent then return end
        local y = fr.Position.Y.Offset
        local tw = TweenService:Create(fr, TweenInfo.new(0.22, Enum.EasingStyle.Quad, Enum.EasingDirection.In), {
            Position = UDim2.new(1, 34, 0, y),
        })
        tw.Completed:Connect(function() pcall(function() fr:Destroy() end) end)
        tw:Play()
    end)
end

-- Janela
local main = mk("Frame", {
    Size = UDim2.fromOffset(380, 468),
    Position = UDim2.new(0.5, -190, 0.5, -234),
    BackgroundColor3 = COLORS.bg,
    BorderSizePixel = 0,
    Active = false,
    ZIndex = 1,
}, gui)
round(main, 14); stroke(main, COLORS.purple, 2)
mk("UIGradient", { Rotation = 90, Color = ColorSequence.new(COLORS.panel, COLORS.bg) }, main)

local top = mk("Frame", {
    Size = UDim2.new(1, 0, 0, 54),
    BackgroundTransparency = 1,
    Active = true,
    ZIndex = 3,
}, main)
lbl(top, "VOID HUB", UDim2.new(1, -80, 0, 26), UDim2.fromOffset(16, 6), 20, COLORS.purple, true)
lbl(top, "LAB / BOUNDARY EDITION", UDim2.new(1, -80, 0, 16), UDim2.fromOffset(17, 31), 9, COLORS.muted, true)
local closeB = btn(top, "×", UDim2.fromOffset(30, 28), UDim2.new(1, -42, 0, 12))
closeB.TextSize = 18
closeB.MouseButton1Click:Connect(function()
    gui.Enabled = false
    toast("GUI oculta — " .. tostring(CONFIG.KEYBIND.Name) .. " reabre", COLORS.muted)
end)
mk("Frame", {
    Size = UDim2.new(1, -28, 0, 1), Position = UDim2.fromOffset(14, 54),
    BackgroundColor3 = COLORS.purpleD, BorderSizePixel = 0,
}, main)

-- Abas
local tabBar = mk("Frame", {
    Size = UDim2.new(1, -28, 0, 32), Position = UDim2.fromOffset(14, 64),
    BackgroundTransparency = 1, Active = false, ZIndex = 2,
}, main)
local pages = {}
local function makePage(name)
    local p = mk("Frame", {
        Name = name, Size = UDim2.new(1, -28, 1, -110), Position = UDim2.fromOffset(14, 104),
        BackgroundTransparency = 1, Visible = false, Active = false, ZIndex = 2,
    }, main)
    pages[name] = p
    return p
end
local pageFarm = makePage("Farm")
local pageCal = makePage("Calibration")
local pageAbout = makePage("About")

local TABS = { "Farm", "Calibration", "About" }
local tabBtns = {}
local function showPage(name)
    for n, p in pairs(pages) do p.Visible = (n == name) end
    for n, b in pairs(tabBtns) do setBase(b, n == name and COLORS.purpleD or COLORS.panel2) end
end
for i, name in ipairs(TABS) do
    local b = btn(tabBar, name, UDim2.new(1/3, -4, 1, 0), UDim2.new((i - 1)/3, (i - 1) * 2, 0, 0))
    tabBtns[name] = b
    b.MouseButton1Click:Connect(function() showPage(name) end)
end

-- Checkbox helper
local function checkboxRow(parent, y, title, getVal, setVal)
    local row = mk("TextButton", {
        Size = UDim2.new(1, 0, 0, 26),
        Position = UDim2.fromOffset(0, y),
        BackgroundTransparency = 1,
        Text = "", AutoButtonColor = false,
        Active = true, ZIndex = 2,
    }, parent)
    lbl(row, title, UDim2.new(1, -36, 1, 0), UDim2.fromOffset(2, 0), 11, COLORS.white, true)
    local box = mk("Frame", {
        Size = UDim2.fromOffset(22, 22),
        Position = UDim2.new(1, -24, 0.5, -11),
        BackgroundColor3 = COLORS.panel2,
        BorderSizePixel = 0, Active = false,
    }, row)
    round(box, 5)
    stroke(box, COLORS.purpleD, 1)
    local check = lbl(box, "", UDim2.new(1, 0, 1, 0), UDim2.fromOffset(0, 0), 15, COLORS.green, true, Enum.TextXAlignment.Center)
    local function render()
        local on = getVal()
        check.Text = on and "✓" or ""
        box.BackgroundColor3 = on and COLORS.purpleD or COLORS.panel2
    end
    row.MouseButton1Click:Connect(function()
        setVal(not getVal())
        render()
    end)
    render()
    return render
end

-- ===== Farm =====
lbl(pageFarm, "MODE PRESETS", UDim2.new(1, 0, 0, 16), UDim2.fromOffset(2, 0), 10, COLORS.muted, true)
local modeRow = mk("Frame", {
    Size = UDim2.new(1, 0, 0, 30), Position = UDim2.fromOffset(0, 18), BackgroundTransparency = 1, Active = false,
}, pageFarm)
local function selectMode(name, cap)
    CONFIG.MAX_COINS = cap
    state.status = string.format("Modo %s (%d moedas)", name, cap)
    toast(string.format("Limite: %d moedas", cap), COLORS.purple)
end
local m1 = btn(modeRow, "Ordinary 40", UDim2.new(1/3, -4, 1, 0), UDim2.new(0, 0, 0, 0))
local m2 = btn(modeRow, "Elite 50", UDim2.new(1/3, -4, 1, 0), UDim2.new(1/3, 2, 0, 0))
local m3 = btn(modeRow, "Custom", UDim2.new(1/3, -4, 1, 0), UDim2.new(2/3, 4, 0, 0))
m1.MouseButton1Click:Connect(function() selectMode("Ordinary", 40) end)
m2.MouseButton1Click:Connect(function() selectMode("Elite", 50) end)
m3.MouseButton1Click:Connect(function() selectMode("Custom", CONFIG.MAX_COINS) end)

local startBtn = btn(pageFarm, "START FARM", UDim2.new(1, 0, 0, 46), UDim2.fromOffset(0, 58))
startBtn.TextSize = 15

local progTrack = mk("Frame", {
    Size = UDim2.new(1, 0, 0, 16), Position = UDim2.fromOffset(0, 116),
    BackgroundColor3 = COLORS.panel2, BorderSizePixel = 0, Active = false,
}, pageFarm)
round(progTrack, 8)
local progFill = mk("Frame", {
    Size = UDim2.new(0, 0, 1, 0), BackgroundColor3 = COLORS.purple, BorderSizePixel = 0, Active = false,
}, progTrack)
round(progFill, 8)
mk("UIGradient", { Color = ColorSequence.new(COLORS.purple, Color3.fromRGB(218, 162, 255)) }, progFill)
local progText = lbl(progTrack, "0 / 40", UDim2.new(1, 0, 1, 0), UDim2.fromOffset(0, 0), 10, COLORS.white, true, Enum.TextXAlignment.Center)

local statusCard = mk("Frame", {
    Size = UDim2.new(1, 0, 0, 46), Position = UDim2.fromOffset(0, 142),
    BackgroundColor3 = COLORS.panel, BorderSizePixel = 0, Active = false,
}, pageFarm)
round(statusCard, 8); stroke(statusCard, COLORS.purpleD, 1)
local dot = mk("Frame", {
    Size = UDim2.fromOffset(10, 10), Position = UDim2.fromOffset(12, 18),
    BackgroundColor3 = COLORS.muted, BorderSizePixel = 0, Active = false,
}, statusCard)
round(dot, 5)
local statusLbl = lbl(statusCard, "Status: Idle", UDim2.new(1, -40, 1, -8), UDim2.fromOffset(30, 5), 11, COLORS.muted, false)
statusLbl.TextWrapped = true

local function statBox(x, caption)
    local f = mk("Frame", {
        Size = UDim2.fromOffset(110, 44), Position = UDim2.fromOffset(x, 200),
        BackgroundColor3 = COLORS.panel, BorderSizePixel = 0, Active = false,
    }, pageFarm)
    round(f, 8); stroke(f, COLORS.purpleD, 1)
    local val = lbl(f, "0", UDim2.new(1, -8, 0, 22), UDim2.fromOffset(4, 4), 16, COLORS.purple, true, Enum.TextXAlignment.Center)
    local cap = lbl(f, caption, UDim2.new(1, -8, 0, 14), UDim2.fromOffset(4, 25), 8, COLORS.muted, true, Enum.TextXAlignment.Center)
    return val
end
local statCoins = statBox(0, "COINS FARMED")
local statResets = statBox(120, "RESETS")
local statSpeed = statBox(240, "EFFECT. SPEED")

-- NOVO: checkbox Auto Reset
local autoResetRender = checkboxRow(pageFarm, 252, "Auto Reset ao encher bolsa",
    function() return CONFIG.AUTO_RESET end,
    function(v)
        CONFIG.AUTO_RESET = v
        toast("Auto Reset: " .. (v and "LIGADO" or "DESLIGADO"), v and COLORS.green or COLORS.amber)
    end)

local tip = lbl(pageFarm,
    "Movimento elaborado (Sine + jitter + variação). Distância validada antes do toque. Ajuste na aba Calibration.",
    UDim2.new(1, -4, 0, 42), UDim2.fromOffset(2, 286), 10, COLORS.muted, false)
tip.TextWrapped = true
tip.TextYAlignment = Enum.TextYAlignment.Top

-- ===== Calibration =====
local function rowControl(parent, y, title, hint, min, max, step, getVal, setVal)
    lbl(parent, title, UDim2.new(1, 0, 0, 15), UDim2.fromOffset(2, y), 11, COLORS.white, true)
    lbl(parent, hint, UDim2.new(1, 0, 0, 12), UDim2.fromOffset(2, y + 15), 9, COLORS.muted, false)
    local minus = btn(parent, "-", UDim2.fromOffset(34, 28), UDim2.fromOffset(0, y + 30))
    local box = mk("TextBox", {
        Size = UDim2.fromOffset(92, 28), Position = UDim2.fromOffset(40, y + 30),
        BackgroundColor3 = COLORS.panel2, BorderSizePixel = 0,
        Text = tostring(getVal()), TextColor3 = COLORS.white,
        Font = Enum.Font.GothamBold, TextSize = 13,
        ClearTextOnFocus = false, TextXAlignment = Enum.TextXAlignment.Center,
        Active = true, ZIndex = 2,
    }, parent)
    round(box, 7); stroke(box, COLORS.purpleD, 1)
    local plus = btn(parent, "+", UDim2.fromOffset(34, 28), UDim2.fromOffset(138, y + 30))
    local function apply(v)
        v = math.clamp(math.floor((tonumber(v) or getVal()) * 100 + 0.5) / 100, min, max)
        setVal(v); box.Text = tostring(v)
    end
    minus.MouseButton1Click:Connect(function() apply(getVal() - step) end)
    plus.MouseButton1Click:Connect(function() apply(getVal() + step) end)
    box.FocusLost:Connect(function() apply(box.Text) end)
    return box, apply
end

rowControl(pageCal, 0, "BASE SPEED", "Fronteira comum: 50-60 studs/s", 8, 120, 2,
    function() return CONFIG.BASE_SPEED end,
    function(v) CONFIG.BASE_SPEED = v end)
rowControl(pageCal, 68, "TOUCH RADIUS", "Limite comum de toque: 8.0 studs", 4, 20, 0.5,
    function() return CONFIG.TOUCH_RADIUS end,
    function(v) CONFIG.TOUCH_RADIUS = v end)
rowControl(pageCal, 136, "DEST JITTER", "Desvio do destino (studs)", 0, 8, 0.5,
    function() return CONFIG.JITTER end,
    function(v) CONFIG.JITTER = v end)
rowControl(pageCal, 204, "POST-COIN DELAY", "Pausa após coleta (s)", 0.05, 1.0, 0.05,
    function() return CONFIG.POST_DELAY end,
    function(v) CONFIG.POST_DELAY = v end)

local saveCal = btn(pageCal, "SAVE CONFIG", UDim2.new(1, 0, 0, 32), UDim2.fromOffset(0, 276))
saveCal.MouseButton1Click:Connect(function()
    if type(getgenv) == "function" then
        local env = getgenv()
        env.VOID_HUB_CONFIG = {
            BASE_SPEED = CONFIG.BASE_SPEED,
            TOUCH_RADIUS = CONFIG.TOUCH_RADIUS,
            JITTER = CONFIG.JITTER,
            POST_DELAY = CONFIG.POST_DELAY,
            MAX_COINS = CONFIG.MAX_COINS,
            AUTO_RESET = CONFIG.AUTO_RESET,
        }
    end
    toast("Configuracoes salvas", COLORS.green)
end)

-- ===== About =====
lbl(pageAbout, "VOID HUB", UDim2.new(1, 0, 0, 28), UDim2.fromOffset(2, 4), 19, COLORS.purple, true)
local aboutTxt = lbl(pageAbout,
    "Boundary Lab Edition v2\n\nMovimento elaborado (Tween Sine InOut + variação + jitter).\nToque com validação de distância real.\nSem PlatformStand persistente.\nLimpeza em Died/CharacterRemoving.\n\nUse a aba Calibration para testar a fronteira do detector.",
    UDim2.new(1, -4, 0, 180), UDim2.fromOffset(2, 38), 11, COLORS.muted, false)
aboutTxt.TextWrapped = true
aboutTxt.TextYAlignment = Enum.TextYAlignment.Top

-- Arrastar
local function makeDrag(frame, handle)
    local dragging, dragInput, startPos, startFramePos
    handle.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
            dragging = true
            startPos = input.Position
            startFramePos = frame.Position
            input.Changed:Connect(function()
                if input.UserInputState == Enum.UserInputState.End then dragging = false end
            end)
        end
    end)
    handle.InputChanged:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch then
            dragInput = input
        end
    end)
    UserInputService.InputChanged:Connect(function(input)
        if dragging and input == dragInput then
            local d = input.Position - startPos
            frame.Position = UDim2.new(startFramePos.X.Scale, startFramePos.X.Offset + d.X,
                startFramePos.Y.Scale, startFramePos.Y.Offset + d.Y)
        end
    end)
end
makeDrag(main, top)

startBtn.MouseButton1Click:Connect(function()
    if state.running then
        stopFarm(); toast("Farm parado", COLORS.amber)
    else
        startFarm(); toast("Farm iniciado (Boundary)", COLORS.green)
    end
end)

UserInputService.InputBegan:Connect(function(input, processed)
    if processed then return end
    if UserInputService:GetFocusedTextBox() then return end
    if input.KeyCode == CONFIG.KEYBIND then
        gui.Enabled = not gui.Enabled
    end
end)

local uiAlive = true
gui.Destroying:Connect(function() uiAlive = false end)
task.spawn(function()
    while uiAlive and gui.Parent do
        pcall(function()
            local bag = currentBag()
            local limit = CONFIG.MAX_COINS
            progText.Text = string.format("%d / %d", bag, limit)
            local ratio = limit > 0 and math.clamp(bag / limit, 0, 1) or 0
            progFill.Size = UDim2.new(ratio, 0, 1, 0)
            statusLbl.Text = "Status: " .. tostring(state.status)
            if state.running then
                startBtn.Text = "STOP FARM"
                setBase(startBtn, COLORS.redD)
                dot.BackgroundColor3 = COLORS.green
            else
                startBtn.Text = "START FARM"
                setBase(startBtn, COLORS.panel2)
                dot.BackgroundColor3 = COLORS.muted
            end
            statCoins.Text = tostring(state.stats.coins)
            statResets.Text = tostring(state.stats.resets)
            statSpeed.Text = string.format("%.0f-%.0f", CONFIG.BASE_SPEED * (1 - CONFIG.SPEED_VAR), CONFIG.BASE_SPEED)
        end)
        task.wait(0.2)
    end
end)

showPage("Farm")
toast("VOID HUB carregado (v2)", COLORS.purple)

ENV.VOID_HUB = {
    start = startFarm, stop = stopFarm,
    show = function() gui.Enabled = true end,
    hide = function() gui.Enabled = false end,
    state = state, config = CONFIG,
}

print(string.format("[VOID HUB] Loaded | BASE_SPEED=%d | RADIUS=%.1f | JITTER=%.1f | AUTO_RESET=%s",
    CONFIG.BASE_SPEED, CONFIG.TOUCH_RADIUS, CONFIG.JITTER, tostring(CONFIG.AUTO_RESET)))