# Void Hub — Lab / Boundary Edition (v2)

Script Luau para Roblox (executor/client-side) com interface gráfica para farm automático de moedas, voo por tween, reset automático ao encher a bolsa e anti-AFK.

> **Aviso:** este projeto é publicado apenas para estudo, análise e testes de "fronteira" de detecção. Automatizar jogos pode violar os Termos de Serviço do Roblox e do jogo em questão. Use por sua conta e risco.

## Arquivos

| Arquivo | Descrição |
|---|---|
| `voidhub.luau` | Script principal (cópia fiel do arquivo original analisado) |
| `ANALISE.md` | Análise técnica detalhada das falhas encontradas, com linhas e sugestões de correção |
| `README.md` | Este arquivo |

## Recursos

- **GUI** com abas `Farm`, `Calibration` e `About`, arrastável.
- **Farm automático de moedas**: procura o mapa ativo (modelo com `Spawns` e `CoinContainer`), seleciona a moeda mais próxima dentro do alcance e voa até ela.
- **Voo elaborado**: parte flutuante ancorada + tween `Sine InOut` com variação de velocidade e jitter no destino.
- **Coleta via toque**: `firetouchinterest` com validação de distância real antes do toque e tentativa de confirmação da coleta.
- **Auto Reset** (opcional): ao atingir `MAX_COINS`, para o voo, zera a vida do personagem e aguarda o respawn para recomeçar.
- **Anti-AFK**: usa `VirtualUser` no evento `Idled`.
- **Presets** de limite: Ordinary 40, Elite 50 e Custom (ver limitações abaixo).
- **Persistência de configuração** via `getgenv().VOID_HUB_CONFIG`.

## Como usar

1. Execute `voidhub.luau` no executor de sua preferência (o script usa `getgenv`, `gethui`, `firetouchinterest` e `VirtualUser`).
2. A GUI abre automaticamente. Use o botão **START FARM / STOP FARM**.
3. A janela pode ser arrastada pela barra de título; o botão `×` oculta a GUI e a tecla **RightShift** (padrão) mostra/oculta.
4. Opcionalmente, defina configurações antes de executar:

```lua
getgenv().VOID_HUB_CONFIG = {
    BASE_SPEED = 54,      -- studs/s
    TOUCH_RADIUS = 7.8,   -- studs
    JITTER = 1.8,         -- studs
    POST_DELAY = 0.18,    -- segundos
    MAX_COINS = 40,
    AUTO_RESET = true,
    ANTI_AFK = true,
    KEYBIND = Enum.KeyCode.RightShift,
}
```

### Configurações padrão (`DEFAULTS`)

| Chave | Padrão | Descrição |
|---|---|---|
| `BASE_SPEED` | `54` | Velocidade base do tween de voo (studs/s) |
| `SPEED_VAR` | `0.15` | Variação aleatória da velocidade |
| `TOUCH_RADIUS` | `7.8` | Distância máxima validada para o toque |
| `JITTER` | `1.8` | Desvio aleatório (studs) no destino |
| `LIFT` | `-3.8` | Deslocamento vertical do destino em relação à moeda |
| `MAX_TP_DIST` | `280` | Distância máxima para escolher uma moeda |
| `POST_DELAY` | `0.18` | Pausa após cada coleta |
| `LOOP_DELAY` | `0.05` | Pausa base entre iterações do loop |
| `MAX_COINS` | `40` | Limite da bolsa para reset/parada |
| `AUTO_RESET` | `true` | Reseta o personagem ao encher a bolsa |
| `ANTI_AFK` | `true` | Ativa o anti-AFK |
| `KEYBIND` | `Enum.KeyCode.RightShift` | Tecla para exibir/ocultar a GUI |

### API global

Após o carregamento, o script expõe em `getgenv().VOID_HUB`:

- `start()` — inicia o farm
- `stop()` — para o farm e limpa voo, anti-AFK e conexão do remote de moedas
- `show()` / `hide()` — exibe/oculta a GUI
- `state` — tabela de estado interno (status, bolsa, estatísticas, etc.)
- `config` — tabela `CONFIG` em uso

## Falhas encontradas (resumo)

A análise completa, com impacto e sugestão de correção para cada item, está em [`ANALISE.md`](./ANALISE.md). Principais pontos:

| # | Severidade | Falha |
|---|---|---|
| 1 | Alta | **Deadlock no reset**: `handleFullBag` aguarda `CharacterAdded:Wait()` sem timeout; se o respawn não ocorrer, `state.busy` fica `true` para sempre e `startFarm` trava em `while state.busy`. |
| 2 | Alta | **Reset fantasma/loop de resets**: `refreshBag()` só aumenta `state.bag`; UI desatualizada pode restaurar o valor cheio após o reset e disparar novos resets. |
| 3 | Alta | **Bolsa local zerada sem moedas**: quando não há moeda viva no momento, `farmStep` zera `state.bag`, `state.localBag` e `state.cooldown` — o fallback sem UI nunca atinge `MAX_COINS`. |
| 4 | Alta | **Confirmação falsa de coleta**: moeda desaparecer (coletada por outro jogador ou fim de rodada) é tratada como coleta bem-sucedida. |
| 5 | Alta | **Semântica do remote assumida**: `CoinCollected` é interpretado como total acumulado (`max(bag, amount)`); se o servidor enviar incremento (`+1`), a bolsa trava em 1. |
| 6 | Alta | **`state.busy` preso em erro**: `farmLoop` não tem `finally`; erro fora do `pcall` (ex.: `task.wait` com `LOOP_DELAY` negativo vindo da config) mata a thread e deixa `busy = true` para sempre. |
| 7 | Média/Alta | **Stall por distância**: se todas as moedas restantes estiverem além de `MAX_TP_DIST`, `pickCoin` retorna `nil` e o loop espera para sempre sem se aproximar. |
| 8 | Média | **Restauração agressiva de colisão**: `setCollision(false)` força `CanCollide = true` em todas as `BasePart`s do personagem, inclusive acessórios/partes que eram originalmente `false`; e roda mesmo quando o voo nunca foi iniciado. |
| 9 | Média | **Status "Limite (Auto Reset OFF)" sobrescrito** por `"Idle"` no fim de `farmLoop`, e `coinRemoteConn` não é desconectado nesse caminho. |
| 10 | Média | **Vazamento de conexões entre recargas**: handlers de `CharacterRemoving`, `CharacterAdded`, `Died`, `InputBegan` e `UserInputService.InputChanged` não são guardados/desconectados; ao reexecutar o script, handlers antigos continuam ativos. |
| 11 | Média | **Leitura frágil da bolsa**: `readBagFromUI()` varre todos os descendentes de `MainGUI`, pega o maior número encontrado em ancestrais com "coin"/"bag" no nome; pode confundir máximo estático, outro contador ou número com vírgula. |
| 12 | Média | **SAVE CONFIG incompleto**: salva só 6 chaves; descarta `SPEED_VAR`, `LOOP_DELAY`, `ANTI_AFK` e `KEYBIND` definidos pelo usuário. |
| 13 | Média | **Config sem validação de faixa**: apenas o tipo é verificado; valores negativos/enormes/NaN podem causar erros, stalls ou loops infinitos. |
| 14 | Baixa/Média | **Limpeza antes de inicializar**: o script antigo é parado e as GUIs antigas destruídas antes de o novo script terminar de carregar; se o novo falhar no meio, fica sem hub. |
| 15 | Baixa | **Preset Custom fictício**, sem campo para editar o limite personalizado e sem indicação visual do preset ativo. |
| 16 | Baixa | **Vazamentos menores**: conexão `input.Changed` criada a cada arraste, conexão `InputChanged` permanente, `state.cooldown` mantém referências a moedas destruídas, janela arrastável para fora da tela. |
| 17 | Baixa | **Toasts sobrepostos** acima de 5 mensagens em menos de 2,5 s; largura calculada por bytes UTF-8 (acentos contam em dobro). |
| 18 | Baixa | **Rotação suspeita no voo**: `CFrame.Angles(math.pi / 2, yaw, 0)` deita o `HumanoidRootPart` em 90° no eixo X. |
| 19 | Baixa | **`firetouchinterest` só é verificado no momento do toque**; sem a função, o farm continua voando para cada moeda e falhando. |

## Estado

O código foi publicado **como está**, sem correções aplicadas — o objetivo deste repositório é documentar e analisar as falhas. Contribuições com correções são bem-vindas.
