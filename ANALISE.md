# Análise técnica — `voidhub.luau` (VOID HUB v2)

Arquivo analisado: `voidhub.luau` (971 linhas, 36 KB).
Referências de linha correspondem ao arquivo original.

Resumo por severidade:

- **Alta:** 6 itens (deadlock, loop de resets, bolsa local zerada, confirmação falsa, semântica do remote, `busy` preso)
- **Média/Alta:** 1 item (stall por distância)
- **Média:** 6 itens (colisão, status/remote leak, conexões entre recargas, leitura da bolsa, save incompleto, config sem faixa)
- **Baixa/Média e Baixa:** 6 itens (ordem de limpeza, preset custom, vazamentos menores, toasts, rotação, `firetouchinterest`)

---

## 1. [ALTA] Deadlock no auto reset (`handleFullBag` + `startFarm`)

**Linhas:** 416–433 e 512–524

```lua
local ok = pcall(function() LocalPlayer.CharacterAdded:Wait() end)
```

`CharacterAdded:Wait()` não tem timeout. Se o respawn não acontecer — por exemplo:
- o jogo rejeita ou reverte `Humanoid.Health = 0` definido no cliente;
- o personagem está com ForceField/invulnerável;
- o jogo usa sistema de morte/respawn próprio ou não mata por vida zero;

…então a coroutine do farm fica bloqueada para sempre dentro de `handleFullBag`, e `state.busy` permanece `true`.

Consequências:
- `stopFarm()` (503–510) apenas muda `state.running = false` e incrementa `generation`; **não limpa `state.busy`**. A thread presa continua presa.
- Um novo `startFarm()` executa `while state.busy do task.wait(0.03) end` (514) e **trava indefinidamente**. O botão START deixa de funcionar até recarregar o script.
- O clique em STOP durante a espera deixa o estado inconsistente (`running = false`, `busy = true`), e a mensagem da UI nunca reflete o travamento.

**Sugestão:** aguardar respawn com timeout (`CharacterAdded:Wait(5)`) e/ou usar `task.delay`/watchdog; limpar `state.busy` em `finally` (`pcall` externo no `farmLoop`); permitir que `stopFarm` cancele a espera (checar `state.running`/`generation` no timeout).

---

## 2. [ALTA] Loop de resets por UI desatualizada (`refreshBag` monotônico)

**Linhas:** 214–220, 416–433, 459–467, 518

```lua
local function refreshBag()
    local ui = readBagFromUI()
    if ui ~= nil then
        state.hasBagUI = true
        if ui > state.bag then state.bag = ui end
    end
end
```

`state.bag` só pode aumentar a partir da UI; nunca diminui.

Cenário problemático:
1. Bolsa chega a `MAX_COINS`; `handleFullBag` para o voo, mata o personagem e, após 1,2 s do respawn, zera `state.bag = 0` (427).
2. Se o texto da UI ainda mostrar o valor antigo (atraso de replicação, UI que só atualiza ao coletar algo, etc.), a próxima chamada de `refreshBag()` faz `state.bag` voltar ao valor cheio.
3. O próximo `farmStep` vê `currentBag() >= MAX_COINS`, chama `handleFullBag` de novo (após o throttle de 2 s em 417) e o ciclo se repete — o personagem é morto repetidamente sem farmar.

O mesmo vale para `startFarm`: `state.bag = readBagFromUI() or 0` (518) pode restaurar um valor antigo cheio e parar/resetar imediatamente.

**Sugestão:** ler a bolsa de forma autoritativa (estado do servidor/remote) ou aceitar decrementos da UI; após reset, ignorar leituras da UI por alguns segundos ou até a UI refletir valor menor; validar `state.bag` contra a UI lida em vez de usar `max` cego.

---

## 3. [ALTA] Reset da bolsa em qualquer instante sem moedas vivas

**Linhas:** 145–148, 443–452

```lua
local function inRound()
    local _, cc = findActiveMapAndContainer()
    return cc ~= nil, cc
end
```

`findActiveMapAndContainer()` retorna `nil` quando `#bestCoins == 0` (135). Portanto "estar em rodada" é definido como "existir pelo menos uma moeda viva agora".

Em `farmStep`, quando `not active`:

```lua
state.currentContainer = nil
state.cooldown = {}
state.bag = 0
state.localBag = 0
task.wait(0.25)
return
```

Problemas:
- Se todas as moedas da rodada foram coletadas, ou o container fica momentaneamente vazio entre ondas/respawns, o script **zera a bolsa local** (`localBag`) e `state.bag`. No modo sem UI confiável (fallback `localBag`), o contador nunca alcança `MAX_COINS`, então Auto Reset/limite nunca disparam e o farm pode rodar indefinidamente.
- `state.cooldown = {}` é limpo, então moedas que falharam voltam a ser tentadas imediatamente assim que reaparecerem.
- No modo com UI, `state.bag = 0` é sobrescrito por `refreshBag` no próximo passo com o valor da UI (mesmo que seja de uma rodada anterior), contribuindo para o item 2.

**Sugestão:** detectar rodada por estado real do jogo (ex.: `Spawns` presentes, remote de início/fim de rodada, personagem dentro do mapa), não pela existência de moedas; não zerar contadores só porque não há moeda visível agora; separar "aguardando spawn de moedas" de "fora de rodada".

---

## 4. [ALTA] Confirmação falsa de coleta

**Linhas:** 391–409

```lua
while state.running and os.clock() - t0 < 0.65 do
    refreshBag()
    if currentBag() > beforeBag or not isLiveCoin(coin) then
        confirmed = true; break
    end
    task.wait(0.04)
end
```

A condição `or not isLiveCoin(coin)` considera sucesso sempre que a moeda deixa de existir — inclusive quando:
- outro jogador coletou a moeda antes;
- a rodada terminou e as moedas foram removidas;
- o container foi limpo/recriado.

Nesses casos o script incrementa `state.stats.coins` indevidamente. Além disso, quando `hasBagUI` é `true`, `localBag` não é incrementado (407), mas a bolsa real também não mudou; o contador fica errado.

Há ainda o caso de falso negativo: se `firetouchinterest` funcionou mas a UI/remote demorar mais de 0,65 s para refletir, a coleta é marcada como "sem confirmação" (cooldown de 1,5 s) e a moeda já pode ter sumido.

**Sugestão:** confirmar somente por incremento real da bolsa ou por evento do servidor (`CoinCollected`/equivalente); se a moeda sumir sem incremento, não contar estatística nem sucesso; talvez usar tempo maior ou reconciliação posterior.

---

## 5. [ALTA] Semântica do remote `CoinCollected` assumida

**Linhas:** 194–212

```lua
coinRemoteConn = remote.OnClientEvent:Connect(function(a, b)
    local amount = tonumber(b) or tonumber(a)
    if amount then
        state.hasBagUI = true
        state.bag = math.max(state.bag, amount)
    end
end)
```

O código assume que o argumento numérico do remote é a **bolsa acumulada** e usa `max`. Se o servidor enviar o **incremento** da coleta (ex.: `+1`), então:
- `state.bag` fica preso em `1` (ou no maior incremento visto);
- `currentBag()` nunca atinge `MAX_COINS`;
- a confirmação por `currentBag() > beforeBag` quase nunca ocorre (passa a depender do falso positivo do item 4).

Outros problemas:
- `hasBagUI = true` é ativado ao receber qualquer evento, mesmo que os argumentos não sejam a bolsa; se `a`/`b` forem strings numéricas de outra coisa (id, posição), pode contaminar a bolsa.
- `tonumber` em tipos inesperados (Instances/tabelas) sem `pcall` pode gerar erro no handler.
- `bindCoinRemote()` só é chamado no `startFarm`; se o remote ainda não existir/estiver em outro caminho nesse instante, nunca há nova tentativa durante a execução.

**Sugestão:** confirmar o contrato real do remote no jogo (somar incremento vs. atribuir total), tratar argumentos com validação e `pcall`, e tentar religar o remote quando ele aparecer (ex.: `WaitForChild`/`DescendantAdded`) ou revalidar no loop.

---

## 6. [ALTA] `state.busy` fica preso se `farmLoop` lançar erro

**Linhas:** 487–501

```lua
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
    ...
end
```

O `task.wait` da linha 496 (e o trecho final 500) estão **fora** do `pcall`. Se `CONFIG.LOOP_DELAY` for negativo (permitido pela config externa — ver item 13), `task.wait` lança erro; a thread morre sem executar `state.busy = false`. A partir daí:
- `state.running` continua `true` (UI mostra rodando);
- o próximo `startFarm` (ou `stopFarm` + `startFarm`) trava no `while state.busy`;
- `farmLoop` nunca mais roda.

O mesmo ocorre com qualquer erro inesperado no trecho final (por exemplo, se `stopFlight`/`stopAfk` falharem fora de `pcall`).

**Sugestão:** envolver o corpo inteiro do loop e o cleanup em `pcall`/`xpcall`, garantindo `state.busy = false` em todos os caminhos (padrão `finally`), e validar `CONFIG.LOOP_DELAY >= 0`.

---

## 7. [MÉDIA/ALTA] Stall quando as moedas restantes estão além de `MAX_TP_DIST`

**Linhas:** 150–165, 477–482

```lua
local coin, dist, selected = pickCoin(fp.Position, CONFIG.MAX_TP_DIST)
if not coin then
    state.status = "Nenhuma moeda no alcance"
    task.wait(0.12)
    return
end
```

`pickCoin` só considera moedas a até 280 studs (padrão) da posição atual da parte flutuante. Se a próxima moeda estiver mais longe — por exemplo, o mapa é grande, o jogador foi resetado e as moedas restantes estão longe do spawn, ou a última moeda coletada deixou o personagem num canto distante — o script fica em loop de 0,12 s para sempre, sem se mover nem aumentar o alcance progressivamente.

Além disso, `getLiveCoins` (112–119) só olha filhos diretos do `CoinContainer`; moedas dentro de pastas/submodelos são ignoradas, o que também pode levar ao stall ou à detecção errada de "sem rodada".

**Sugestão:** quando não houver moeda dentro de `MAX_TP_DIST`, selecionar a moeda mais próxima sem limite e voar em direção a ela (ou em passos intermediários), respeitando o limite como "distância por salto" e não como filtro absoluto; varrer descendentes do container.

---

## 8. [MÉDIA] `setCollision` restaura `CanCollide = true` cegamente

**Linhas:** 228–233, 294, 314, 440, 506, 527–540

```lua
local function setCollision(enabled)
    local c = getChar(); if not c then return end
    for _, part in ipairs(c:GetDescendants()) do
        if part:IsA("BasePart") then pcall(function() part.CanCollide = not enabled end) end
    end
end
```

- Ao iniciar o voo (`setCollision(true)`), força `CanCollide = false` em **todas** as `BasePart`s do personagem.
- Ao parar (`setCollision(false)`), força `CanCollide = true` em todas — inclusive acessórios/partes que já eram `CanCollide = false` originalmente (chapéus, cabelos, ferramentas, partes de efeito), alterando física/comportamento do personagem.
- `stopFlight()` chama `setCollision(false)` mesmo quando o voo nunca esteve ativo (por exemplo, em `farmStep` quando o root some (440), em `CharacterRemoving`/`Died` via `onGone` (527–540) e em `stopFarm` repetido). Qualquer parte originalmente não colidível do personagem atual passa a colidir.

**Sugestão:** guardar o `CanCollide` original de cada parte antes de alterar e restaurar exatamente esses valores; só aplicar restauração se o voo estava ativo; opcionalmente alterar apenas o `HumanoidRootPart`/membros relevantes.

---

## 9. [MÉDIA] Status de limite sobrescrito e remote não desconectado com Auto Reset OFF

**Linhas:** 460–468, 487–501, 503–510

```lua
else
    state.running = false
    state.status = "Limite (Auto Reset OFF)"
end
return
```

Ao desligar o Auto Reset e atingir o limite, `farmStep` seta `state.running = false` e o status explicativo. Porém `farmLoop` sai do `while` e executa (500):

```lua
if not state.running then stopFlight(); stopAfk(); state.status = "Idle" end
```

O status `"Limite (Auto Reset OFF)"` é imediatamente sobrescrito por `"Idle"` — o usuário não vê o motivo da parada.

Além disso, esse caminho **não desconecta `coinRemoteConn`**; a conexão do remote fica ativa até um `stopFarm()` explícito ou recarga do script.

**Sugestão:** não sobrescrever o status quando a parada foi por limite (ou chamar `stopFarm()` com motivo), e desconectar o remote também nesse caminho (centralizar cleanup em uma função única).

---

## 10. [MÉDIA] Vazamento de conexões entre recargas do script

**Linhas:** 20–27, 503–510, 526–540, 890–914, 925–931

O cleanup inicial (20–27) chama `ENV.VOID_HUB.stop()` e destrói as GUIs antigas. `stopFarm()` desconecta apenas `afkConn`, `state.floatSync`, o tween ativo e `coinRemoteConn`. **Não** são guardadas/desconectadas:

- `LocalPlayer.CharacterRemoving:Connect(onGone)` (528)
- `LocalPlayer.CharacterAdded:Connect(...)` (529)
- `h.Died:Connect(onGone)` (532/539)
- `UserInputService.InputBegan:Connect(...)` (925) — atalho de tecla
- `UserInputService.InputChanged:Connect(...)` dentro de `makeDrag` (907)
- conexões `input.Changed` criadas a cada início de arraste (897)
- eventuais handlers de botões (destruídos junto com a GUI, esses somem)

Ao executar o script novamente (recarregar o hub):
- cada instância antiga mantém seus handlers ativos;
- o handler antigo de `InputBegan` continua respondendo à tecla (mexendo numa GUI já destruída) e acumula um handler novo por recarga;
- os handlers antigos de `CharacterRemoving`/`Died` chamam o `stopFlight()` antigo, cujo `setCollision(false)` atua no personagem **atual** do jogador (ver item 8).

**Sugestão:** manter uma lista de todas as conexões criadas e desconectá-las em `stopFarm`/cleanup global (ou usar uma função `disconnectAll`), e expor isso em `ENV.VOID_HUB.stop`/destroy.

---

## 11. [MÉDIA] `readBagFromUI()` é uma heurística frágil e cara

**Linhas:** 168–192 e chamadas em 394, 459

```lua
local gui = PlayerGui:FindFirstChild("MainGUI")
...
for _, o in ipairs(gui:GetDescendants()) do
    if o:IsA("TextLabel") or o:IsA("TextBox") then
        local txt = tostring(o.Text or "")
        local v = tonumber(txt:match("(%d+)%s*/"))
            or tonumber(txt:match("^%s*(%d+)%s*$"))
        if v and v >= 0 and v <= CONFIG.MAX_COINS + 10 then
            local p = o.Parent
            for _ = 1, 7 do
                ...
                if n:find("coin", 1, true) or n:find("bag", 1, true) then
                    if not best or v > best then best = v end
                    break
                end
                ...
```

Problemas:
- Depende do nome exato `MainGUI` em `PlayerGui`; se o jogo renomear/mudar a estrutura, retorna `nil` para sempre.
- Pega o **maior** número encontrado entre todos os labels/textboxes cujo ancestral (até 7 níveis) contenha "coin" ou "bag" no nome. Pode capturar:
  - o valor máximo exibido (ex.: label "40" ao lado de "0/40");
  - outro contador (moedas totais, tokens, prêmios) dentro de um painel com "coin"/"bag" no nome;
  - formatos com separador de milhar (`"1,234 / 40"` → captura `234` via `(%d+)%s*/`? na verdade casa `234 /` → 234);
  - frações com espaço/formatos diferentes.
- O limite superior `MAX_COINS + 10` é recalculado com o preset atual; números acima são ignorados, podendo causar leitura errada quando a bolsa real excede o limite.
- É executado repetidamente: a cada iteração do loop (459) e a cada 0,04 s durante a janela de confirmação (394–398), varrendo **todos os descendentes** de `MainGUI` com `GetDescendants()` — custo alto em GUIs grandes.

**Sugestão:** localizar o label específico da bolsa por caminho/nome estável e ler apenas esse objeto; usar comparação com o valor anterior validando faixa e formato; evitar varredura completa a cada tick (cachear o objeto do label e só re-localizar se sumir).

---

## 12. [MÉDIA] `SAVE CONFIG` salva apenas parte das configurações

**Linhas:** 865–879 vs. 42–65

```lua
env.VOID_HUB_CONFIG = {
    BASE_SPEED = CONFIG.BASE_SPEED,
    TOUCH_RADIUS = CONFIG.TOUCH_RADIUS,
    JITTER = CONFIG.JITTER,
    POST_DELAY = CONFIG.POST_DELAY,
    MAX_COINS = CONFIG.MAX_COINS,
    AUTO_RESET = CONFIG.AUTO_RESET,
}
```

O carregamento (59–65) aceita todas as chaves de `DEFAULTS`, incluindo `SPEED_VAR`, `LIFT`, `MAX_TP_DIST`, `LOOP_DELAY`, `ANTI_AFK` e `KEYBIND`. Ao salvar, essas chaves são **descartadas** do `VOID_HUB_CONFIG`. Assim, se o usuário definiu, por exemplo, `ANTI_AFK = false` ou um `KEYBIND` diferente via `getgenv().VOID_HUB_CONFIG`, clicar em SAVE CONFIG faz esses ajustes voltarem ao padrão na próxima recarga.

Detalhe adicional: `getgenv()` é chamado sem `pcall` na linha 868 (após só checar o tipo), e se `getgenv` não existir (ambiente vanilla) o bloco é pulado e o toast ainda diz "Configuracoes salvas".

**Sugestão:** serializar todas as chaves de `DEFAULTS` (ou copiar `CONFIG` inteiro), e tratar ausência de `getgenv` com aviso.

---

## 13. [MÉDIA] Configuração externa sem validação de faixa

**Linhas:** 42–65

```lua
if DEFAULTS[k] ~= nil and type(v) == type(DEFAULTS[k]) then
    CONFIG[k] = v
end
```

Só o tipo é validado; valores numéricos não têm faixa/NaN/infinito verificados. Exemplos de efeitos:
- `LOOP_DELAY` negativo → erro em `task.wait` dentro de `farmLoop` → `state.busy` preso (item 6).
- `POST_DELAY` negativo → erro em `task.wait` dentro de `flyToCoinElaborate` (pcall do `farmStep` captura, mas o loop fica em ciclos de erro/0,3 s).
- `MAX_COINS <= 0` → `currentBag() >= MAX_COINS` sempre verdadeiro → reset/parada imediata em loop.
- `MAX_TP_DIST` negativo → `pickCoin` nunca encontra moeda → stall permanente.
- `TOUCH_RADIUS`/`JITTER` negativos ou enormes → validações sem sentido ou destinos muito longe.
- `BASE_SPEED` negativo é parcialmente amortecido por `math.max(8, ...)` (357), mas os valores salvos/Exibidos ficam estranhos.
- `KEYBIND` pode ser qualquer `EnumItem` (não necessariamente `Enum.KeyCode`), fazendo o atalho nunca casar.

**Sugestão:** validar faixas plausíveis (ou pelo menos `>= 0`, finito, e limites máximos) na carga, com fallback para o default e aviso.

---

## 14. [BAIXA/MÉDIA] Limpeza do hub antigo antes da inicialização completa

**Linhas:** 20–27 e 964–969

O script para o hub antigo e destrói as GUIs antigas logo no início. Se a nova execução falhar antes de chegar ao final (por exemplo, erro em `UI_PARENT` improvável, config com metatable problemática em `pairs(ENV.VOID_HUB_CONFIG)`, erro de formatação/criação de instância, ou o próprio ambiente do executor), o jogador fica sem hub algum e sem `ENV.VOID_HUB` válido.

**Sugestão:** construir o novo hub primeiro e só então parar/destruir o antigo; ou envolver a inicialização em `pcall` com restauração.

---

## 15. [BAIXA] Preset "Custom" fictício

**Linhas:** 759–769, 813–819

```lua
m3.MouseButton1Click:Connect(function() selectMode("Custom", CONFIG.MAX_COINS) end)
```

"Custom" apenas reaplica o `MAX_COINS` atual; não existe campo/controle na UI para editar o limite personalizado. Os botões também não mostram qual preset está ativo. O único modo de personalizar é via `getgenv().VOID_HUB_CONFIG` antes de carregar (e depois salvar via SAVE CONFIG).

**Sugestão:** adicionar um `rowControl`/TextBox para `MAX_COINS` na aba Calibration ou tratar "Custom" abrindo esse campo; destacar visualmente o preset selecionado.

---

## 16. [BAIXA] Vazamentos e atritos menores de UI/estado

- **`makeDrag` (890–914):** a cada início de arraste cria `input.Changed:Connect(...)` sem nunca desconectar; a conexão `UserInputService.InputChanged` é permanente (também vaza entre recargas do script).
- **Janela sem clamp:** arrastar pode jogar a `main` para fora da tela; não há como recuperá-la sem recarregar (a tecla só mostra/oculta; posição não reseta).
- **`state.cooldown` (154–164, 402):** entradas expiradas e moedas destruídas só são removidas quando o mapa/container muda ou `startFarm/stopFarm` resetam a tabela; durante a rodada, referências a instâncias destruídas ficam retidas.
- **Hover tweens (589–594):** cada `MouseEnter`/`MouseLeave` cria um tween novo sem cancelar o anterior; em movimento rápido podem competir pela mesma propriedade.
- **`btn`/`setBase`:** o loop de UI (935–959) sobrescreve a cor do botão START a cada 0,2 s, conflitando com o hover.
- **`toast` (627–659):** com mais de 5 toasts em menos de 2,5 s, o novo reutiliza a mesma linha (`% 5`) de um toast ainda visível, sobrepondo-os; largura usa `#msg` (bytes UTF-8), então acentos contam em dobro.
- **`getUiParent`/`mk`:** `mk` engole erros de propriedades com `pcall` por propriedade, dificultando detectar bugs de UI.
- **`LocalPlayer` loop (37–38):** `Players.LocalPlayer` nunca é `nil` no contexto cliente; laço inofensivo, mas redundante.

---

## 17. [BAIXA] Rotação do voo deita o personagem

**Linhas:** 262–286, em especial 278

```lua
local dest = CFrame.new(fp.Position) * CFrame.Angles(math.pi / 2, yaw, 0)
```

O `CFrame.Angles` usa `math.pi / 2` no eixo X, deitando o `HumanoidRootPart` em 90° a cada Heartbeat durante o voo. Isso não é necessário para mover o personagem até a posição da parte flutuante; tende a causar animação/postura estranhas e pode interagir mal com estados do `Humanoid`, câmera e sistemas anti-cheat (o script é focado em "fronteira" de detecção). O usual é manter a orientação vertical (ou usar `CFrame.lookAt`/apenas yaw).

Também vale notar: desabilitar `CanCollide` em todas as partes e depender do `Heartbeat` para sincronizar o root significa que, se a parte flutuante for removida externamente ou o sync parar sem cleanup, o personagem pode cair pelo mapa sem colisão até o próximo ciclo detectar o problema (475).

**Sugestão:** revisar a rotação; manter watchdog de voo para restaurar colisão/posição se a parte flutuante desaparecer inesperadamente.

---

## 18. [BAIXA] `firetouchinterest` só é verificado durante o toque

**Linhas:** 320–333

A checagem `if type(firetouchinterest) ~= "function"` ocorre dentro de `touchCoinSafe`, ou seja, depois de o script já ter voado até a moeda. Em ambientes sem `firetouchinterest`, cada moeda gera status `"firetouchinterest indisponivel"`, a coleta falha, entra cooldown e o farm continua tentando moedas indefinidamente.

**Sugestão:** validar na inicialização/`startFarm`, e se ausente, não iniciar (ou parar com mensagem clara).

---

## Observações gerais de qualidade

- Não há testes automatizados nem validação de sintaxe no repositório (o script depende de APIs de executor: `getgenv`, `gethui`, `firetouchinterest`, `VirtualUser`).
- O script assume estrutura específica do jogo (`workspace` com modelo tendo `Spawns` e `CoinContainer` com filhos diretos `Coin_Server` contendo `TouchInterest` e `CoinVisual`; GUI `MainGUI` com rótulos de bolsa). Qualquer mudança do jogo quebra essas heurísticas.
- Várias operações de leitura de estado são repetitivas e caras para um loop de ~50 ms (múltiplas varreduras de `workspace` e `MainGUI` por iteração); cachear referências reduziria custo e detecção.

---

## Status na v3

Todos os 18 itens acima (mais o de `firetouchinterest`) foram **corrigidos** em `voidhub.luau`. Cada seção mantém a linha e a sugestão originais como referência histórica; a correspondência entre falha e correção está na tabela "Correções aplicadas na v3" do [`README.md`](./README.md).

## Achados do teste em jogo (v3.1)

A execução real no jogo mostrou duas premissas erradas na v2/v3, que a leitura estática não revelava:

- **`CoinCollected` recebe `(tipo, atual, capacidade, extra)`**, não um único número. Exemplo capturado: `("SnowToken", 1, 50, table)`. O contador é cumulativo e chega depois de a moeda sumir.
- **Os labels de moedas em `MainGUI.Game.CoinBags` são saldo de lobby** (sempre `0` durante o farm), não a bolsa da rodada. A v2 escolhia um deles por heurística de nome e ficava presa em `0`.

Os itens 2 (reset fantasma), 4 (confirmação falsa), 5 (semântica do remote) e 11 (leitura frágil) acima dependiam dessas premissas; as correções correspondentes na v3.1 estão descritas no README.
