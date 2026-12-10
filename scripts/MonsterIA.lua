------------------------------------------------------------
-- MonsterIA.lua
------------------------------------------------------------

local ndb      = require("ndb")
local dialogs  = require("dialogs")
local internet = require("internet")
local json     = require("json")
local GUI      = require("gui")
local Firecast = require("firecast")
local rrpg     = require("rrpg")
local SceneLib = require("scene")

GEMINI_PROXY_URL = GEMINI_PROXY_URL or "http://127.0.0.1:7000/gemini"
-- A ponte usa somente HTTP local. Não há token, cookie ou ID de campanha
-- configurável no Firecast: o proxy entrega cada transferência enfileirada.
-- Esta rota continua disponível para a ação manual "Buscar do SAO-NODE".
SAO_NODE_PROXY_URL = SAO_NODE_PROXY_URL or "http://127.0.0.1:7000/sao-node/monster-xml"
SAO_NODE_BRIDGE_URL = SAO_NODE_BRIDGE_URL or "http://127.0.0.1:7000"
local BRIDGE_POLL_INTERVAL_MS = 3000
local BRIDGE_REQUEST_TIMEOUT_MS = 10000
local saoNodeBridge = {
    consumerId = nil,
    timer = nil,
    enabled = false,
    targetForm = nil,
    inFlight = false,
    activeRequest = nil,
    generation = 0,
    forms = {},
    seen = {},
    pendingAcks = {},
    ackRequests = {},
    connection = nil,
    lastStatus = "",
    statusCode = "paused",
    statusDetail = "",
    lastTransferDetail = ""
}
local aplicarXMLNaFichaComConfirmacao

------------------------------------------------------------
-- UTILS
------------------------------------------------------------

local function cleanText(s)
    if not s then return "" end
    s = s:gsub("\r", " "):gsub("\n", " ")
    s = s:gsub("%s+", " ")
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function xmlDecode(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", '\"')
        :gsub("&apos;", "'"):gsub("&amp;", "&"))
end

local function normalize(s)
    if not s then return "" end
    s = cleanText(s)
    return s:lower()
end

local function trimMultiline(text)
    return (text:gsub("\r\n?", "\n"):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Older imports may contain UTF-8 bytes that were decoded as Windows-1252.
local function repairImportedText(text)
    if not text:find("[\194-\244]") or not utf8.len(text) then return text end

    local windows1252 = {
        [0x20AC] = 0x80, [0x201A] = 0x82, [0x0192] = 0x83, [0x201E] = 0x84,
        [0x2026] = 0x85, [0x2020] = 0x86, [0x2021] = 0x87, [0x02C6] = 0x88,
        [0x2030] = 0x89, [0x0160] = 0x8A, [0x2039] = 0x8B, [0x0152] = 0x8C,
        [0x017D] = 0x8E, [0x2018] = 0x91, [0x2019] = 0x92, [0x201C] = 0x93,
        [0x201D] = 0x94, [0x2022] = 0x95, [0x2013] = 0x96, [0x2014] = 0x97,
        [0x02DC] = 0x98, [0x2122] = 0x99, [0x0161] = 0x9A, [0x203A] = 0x9B,
        [0x0153] = 0x9C, [0x017E] = 0x9E, [0x0178] = 0x9F
    }
    local chars = {}
    for _, code in utf8.codes(text) do chars[#chars + 1] = code end

    local result = {}
    local index = 1
    while index <= #chars do
        local first = chars[index]
        local repaired = nil
        if first >= 0xC2 and first <= 0xF4 then
            local size = first < 0xE0 and 2 or (first < 0xF0 and 3 or 4)
            local bytes = {first}
            for offset = 1, size - 1 do
                local code = chars[index + offset]
                local byte = windows1252[code] or code
                if byte == nil or byte < 0x80 or byte >= 0xC0 then break end
                bytes[#bytes + 1] = byte
            end
            if #bytes == size then
                local candidate = string.char(table.unpack(bytes))
                if utf8.len(candidate) then repaired = candidate end
            end
            if repaired then index = index + size - 1 end
        end
        result[#result + 1] = repaired or utf8.char(first)
        index = index + 1
    end
    return table.concat(result)
end

local function arredondarInteiro(valor)
    return math.floor((tonumber(valor) or 0) + 0.5)
end

local function talemark(codigo)
    return "[" .. utf8.char(0xA7) .. codigo .. "]"
end

local CORES_ROLAGEM = {
    ataque = "K3",
    dano = "K4",
    pericia = "K2",
    resistencia = "K7",
    padrao = "K1"
}

local DEBUG_IMPERSONACAO = false
local _debugImpersonacaoJaMostrou = false

local function colorirResultado(texto, categoria)
    local cor = CORES_ROLAGEM[categoria] or CORES_ROLAGEM.padrao
    return string.format("%s%s%s", talemark(cor), texto or "", talemark("K1"))
end

local function colorirRotulo(texto, categoria)
    local cor = CORES_ROLAGEM[categoria] or CORES_ROLAGEM.padrao
    return string.format("%s%s%s", talemark(cor), texto or "", talemark("K1"))
end

local function montarCabecalhoRolagem(rotulo, categoria)
    local titulo = cleanText(rotulo)
    local prefixo, resto = titulo:match("^(.-:%s*)(.*)$")

    if prefixo ~= nil then
        return string.format("%s%s", colorirRotulo(prefixo, categoria), resto or "")
    end

    return colorirRotulo(titulo, categoria)
end

local function formatarExpressaoDano(texto)
    local expr = cleanText(texto)

    expr = expr:gsub("%s*([%+%-])%s*", " %1 ")
    expr = expr:gsub("%s+", " ")
    expr = expr:gsub("(%d+)([dD]%d+)", "%1" .. talemark("K2") .. "%2" .. talemark("K1"))

    return expr
end

local function montarLinhaDano(nomeAtaque, expressao, resultados, total)
    local titulo = cleanText(nomeAtaque)
    local tituloFmt = titulo

    if titulo:match("^[Dd]") then
        tituloFmt = "[Â§K2]" .. titulo .. "[Â§K1]"
    end

    local linha = string.format("%s - %s", titulo, formatarExpressaoDano(expressao))
    local resultadoFinal = colorirResultado(string.format("%s%d%s", talemark("B"), total, talemark("B")), "dano")

    if resultados ~= nil then
        resultadoFinal = string.format("[ %s ] = %s", resultados, resultadoFinal)
    end

    return string.format("%s = %s", linha, resultadoFinal)
end

local function montarLinhaAtaque(nomeAtaque, expressao, resultados, total)
    local titulo = cleanText(nomeAtaque)
    local linha = string.format("[Â§K3]Ataque: [Â§K1]%s - %s", titulo, formatarExpressaoDano(expressao))
    local resultadoFinal = colorirResultado(string.format("%s%d%s", talemark("B"), total, talemark("B")), "ataque")

    if resultados ~= nil then
        resultadoFinal = string.format("[ %s ] = %s", resultados, resultadoFinal)
    end

    return string.format("%s = %s", linha, resultadoFinal)
end

local function categoriaDaRolagem(rotulo)
    local txt = normalize(rotulo)

    if txt:find("fortitude", 1, true) or txt:find("reflexos", 1, true) or txt:find("vontade", 1, true) then
        return "resistencia"
    end

    return "pericia"
end

montarLinhaDano = function(nomeAtaque, expressao, resultados, total)
    local titulo = cleanText(nomeAtaque)
    local linha = string.format("%s - %s", montarCabecalhoRolagem("Dano: " .. titulo, "dano"), formatarExpressaoDano(expressao))
    local resultadoFinal = colorirResultado(string.format("%s%d%s", talemark("B"), total, talemark("B")), "dano")

    if resultados ~= nil then
        resultadoFinal = string.format("[ %s ] = %s", resultados, resultadoFinal)
    end

    return string.format("%s = %s", linha, resultadoFinal)
end

montarLinhaAtaque = function(nomeAtaque, expressao, resultados, total)
    local titulo = cleanText(nomeAtaque)
    local linha = string.format("%s - %s", montarCabecalhoRolagem("Ataque: " .. titulo, "ataque"), formatarExpressaoDano(expressao))
    local resultadoFinal = colorirResultado(string.format("%s%d%s", talemark("B"), total, talemark("B")), "ataque")

    if resultados ~= nil then
        resultadoFinal = string.format("[ %s ] = %s", resultados, resultadoFinal)
    end

    return string.format("%s = %s", linha, resultadoFinal)
end

local function montarLinhaRolagemGenerica(rotulo, expressao, resultados, total, categoria)
    local linha = string.format("%s - %s", montarCabecalhoRolagem(rotulo, categoria), formatarExpressaoDano(expressao))
    local resultadoFinal = colorirResultado(string.format("%s%d%s", talemark("B"), total, talemark("B")), categoria)

    if resultados ~= nil then
        resultadoFinal = string.format("[ %s ] = %s", resultados, resultadoFinal)
    end

    return string.format("%s = %s", linha, resultadoFinal)
end

local function formatarResultadosDosDados(rolagem)
    local grupos = {}

    for _, op in ipairs(rolagem.ops or {}) do
        if op.tipo == "dado" and type(op.resultados) == "table" and #op.resultados > 0 then
            local resultados = {}

            for i, resultado in ipairs(op.resultados) do
                resultados[i] = tostring(arredondarInteiro(resultado))
            end

            grupos[#grupos + 1] = table.concat(resultados, ", ")
        end
    end

    if #grupos == 0 then
        return nil
    end

    return table.concat(grupos, " | ")
end

local function resolverBibPersonagem(obj)
    if obj == nil then
        return nil
    end

    local personagem = rrpg.getPersonagemDe(obj)
    if personagem ~= nil then
        return personagem
    end

    local bibItem = rrpg.getBibliotecaItemDe(obj)
    if bibItem ~= nil and bibItem.isType ~= nil and bibItem:isType("personagem") then
        return bibItem
    end

    return nil
end

local function resolverControleRaiz(contexto)
    local atual = contexto
    local ultimo = contexto

    while atual ~= nil and atual.getParent ~= nil do
        ultimo = atual
        atual = atual:getParent()
    end

    return ultimo
end

local function resolverPersonagemPrincipalDoJogador(chat, contexto)
    local mesa = nil

    if chat ~= nil and chat.room ~= nil then
        mesa = chat.room
    elseif contexto ~= nil then
        mesa = Firecast.getMesaDe(contexto)
    end

    if mesa == nil or mesa.me == nil then
        return nil
    end

    local personagemId = tonumber(mesa.me.personagemPrincipal or 0) or 0
    if personagemId == 0 then
        return nil
    end

    local function buscarNaBiblioteca(item)
        if item == nil then
            return nil
        end

        local codigoInterno = tonumber(item.codigoInterno or 0) or 0
        if codigoInterno == personagemId and item.isType ~= nil and item:isType("personagem") then
            return item
        end

        for _, filho in ipairs(item.filhos or {}) do
            local achado = buscarNaBiblioteca(filho)
            if achado ~= nil then
                return achado
            end
        end

        return nil
    end

    if mesa.findBibliotecaItem ~= nil then
        local personagem = mesa:findBibliotecaItem(personagemId)
        if personagem ~= nil and personagem.isType ~= nil and personagem:isType("personagem") then
            return personagem
        end
    end

    local personagem = buscarNaBiblioteca(mesa.biblioteca)
    if personagem ~= nil then
        return personagem
    end

    personagem = rrpg.objectFromID(personagemId)
    if personagem ~= nil and personagem.isType ~= nil and personagem:isType("personagem") then
        return personagem
    end

    return nil
end

local function resolverPersonagemDaFicha(nodo, contexto, chat)
    local personagem = resolverBibPersonagem(contexto)

    if personagem ~= nil then
        return personagem
    end

    local raizDoControle = resolverControleRaiz(contexto)
    personagem = resolverBibPersonagem(raizDoControle)

    if personagem ~= nil then
        return personagem
    end

    if nodo == nil then
        return nil
    end

    personagem = resolverBibPersonagem(nodo)

    if personagem ~= nil then
        return personagem
    end

    local raiz = ndb.getRoot(nodo)
    if raiz ~= nil then
        personagem = resolverBibPersonagem(raiz)
        if personagem ~= nil then
            return personagem
        end

        local pai = ndb.getParent(raiz)
        while pai ~= nil do
            personagem = resolverBibPersonagem(pai)
            if personagem ~= nil then
                return personagem
            end
            pai = ndb.getParent(pai)
        end
    end

    return resolverPersonagemPrincipalDoJogador(chat, contexto)
end

local function resolverImpersonationDaFicha(nodo, contexto, chat, npcInfo)
    local personagem = resolverPersonagemDaFicha(nodo, contexto, chat)
    local nomeNpc = cleanText((npcInfo and npcInfo.name) or (personagem and personagem.nome) or (nodo and nodo.nome) or "")
    local avatarNpc = cleanText((npcInfo and npcInfo.avatar) or (personagem and personagem.avatar) or (nodo and nodo.imagemURL) or "")

    if avatarNpc == "" and nodo ~= nil then
        avatarNpc = cleanText(nodo.imagemURL or "")
    end

    if nomeNpc == "" then
        nomeNpc = "Criatura"
    end

    if nodo ~= nil and avatarNpc ~= "" and cleanText(nodo.imagemURL or "") ~= avatarNpc then
        nodo.imagemURL = avatarNpc
    end

    return {
        mode = "character",
        name = nomeNpc,
        avatar = avatarNpc
    }
end

local function diagnosticarImpersonacao(nodo, contexto, chat, impersonation)
    if not DEBUG_IMPERSONACAO or _debugImpersonacaoJaMostrou then
        return
    end

    if cleanText(impersonation.name or "") ~= "Criatura" and cleanText(impersonation.avatar or "") ~= "" then
        return
    end

    _debugImpersonacaoJaMostrou = true

    local personagem = resolverPersonagemDaFicha(nodo, contexto, chat)
    local mesa = nil
    local meuJogador = nil
    local personagemPrincipalId = 0

    if chat ~= nil and chat.room ~= nil then
        mesa = chat.room
    elseif contexto ~= nil then
        mesa = Firecast.getMesaDe(contexto)
    end

    if mesa ~= nil then
        meuJogador = mesa.me
    end

    if meuJogador ~= nil then
        personagemPrincipalId = tonumber(meuJogador.personagemPrincipal or 0) or 0
    end

    showMessage(table.concat({
        "[DEBUG NPC]",
        "impersonation.name = " .. tostring(impersonation.name or ""),
        "impersonation.avatar = " .. tostring(impersonation.avatar or ""),
        "personagem = " .. tostring(personagem and personagem.nome or "nil"),
        "personagem.avatar = " .. tostring(personagem and personagem.avatar or "nil"),
        "nodo.nome = " .. tostring(nodo and nodo.nome or "nil"),
        "nodo.imagemURL = " .. tostring(nodo and nodo.imagemURL or "nil"),
        "personagemPrincipal = " .. tostring(personagemPrincipalId)
    }, "\n"))
end

function resolverNomeNpcDaFicha(nodo, contexto, chat, npcInfo)
    local impersonation = resolverImpersonationDaFicha(nodo, contexto, chat, npcInfo)
    return cleanText(impersonation.name or "Criatura")
end

local function enviarLinhaComoNpc(chat, nodo, linha, opts, contexto, npcInfo)
    local impersonation = resolverImpersonationDaFicha(nodo, contexto, chat, npcInfo)
    local nomeNpc = cleanText(impersonation.name or "")

    diagnosticarImpersonacao(nodo, contexto, chat, impersonation)

    if cleanText(impersonation.name or "") ~= "" then
        local ok = pcall(function()
            chat:asyncSendStd(linha, {impersonation = impersonation})
        end)

        if not ok then
            chat:enviarMensagemNPC(nomeNpc, linha)
        end
    elseif cleanText(nomeNpc) ~= "" then
        chat:enviarMensagemNPC(nomeNpc, linha)
    else
        chat:writeEx(linha, opts)
    end
end

local function exibirDanoLocal(chat, nodo, nomeAtaque, expressao, contexto, npcInfo)
    local texto = cleanText(expressao)

    if texto == "" then
        return
    end

    local opts = {
        defaultTextStyle = {
            color = "White",
            fontStyle = {}
        }
    }

    local rolagem = rrpg.interpretarRolagem(texto)

    if rolagem ~= nil and rolagem:getPossuiAlgumDado() then
        rolagem:rolarLocalmente()
        local resultados = formatarResultadosDosDados(rolagem)
        local total = arredondarInteiro(rolagem:getResultado())
        local linha = montarLinhaDano(nomeAtaque or "", texto, resultados, total)

        enviarLinhaComoNpc(chat, nodo, linha, opts, contexto, npcInfo)
    elseif texto:match("^%d+$") then
        local linha = montarLinhaDano(nomeAtaque or "", texto, nil, tonumber(texto))
        enviarLinhaComoNpc(chat, nodo, linha, opts, contexto, npcInfo)
    else
        local linha = string.format("%s - %s", nomeAtaque or "", formatarExpressaoDano(texto))
        enviarLinhaComoNpc(chat, nodo, linha, opts, contexto, npcInfo)
    end
end

local function exibirAtaqueLocal(chat, nodo, nomeAtaque, expressao, contexto, npcInfo)
    local texto = cleanText(expressao)

    if texto == "" then
        return
    end

    local opts = {
        defaultTextStyle = {
            color = "White",
            fontStyle = {}
        }
    }

    local rolagem = rrpg.interpretarRolagem(texto)

    if rolagem ~= nil and rolagem:getPossuiAlgumDado() then
        rolagem:rolarLocalmente()
        local resultados = formatarResultadosDosDados(rolagem)
        local total = arredondarInteiro(rolagem:getResultado())
        local linha = montarLinhaAtaque(nomeAtaque or "", texto, resultados, total)
        enviarLinhaComoNpc(chat, nodo, linha, opts, contexto, npcInfo)
    end
end

function rolarExpressaoComoNpc(chat, nodo, rotulo, expressao, contexto, npcInfo)
    local texto = cleanText(expressao)

    if chat == nil or texto == "" then
        return
    end

    local opts = {
        defaultTextStyle = {
            color = "White",
            fontStyle = {}
        }
    }

    local rolagem = rrpg.interpretarRolagem(texto)

    if rolagem ~= nil and rolagem:getPossuiAlgumDado() then
        rolagem:rolarLocalmente()

        local resultados = formatarResultadosDosDados(rolagem)
        local total = arredondarInteiro(rolagem:getResultado())
        local categoria = categoriaDaRolagem(rotulo)
        local linha = montarLinhaRolagemGenerica(rotulo, texto, resultados, total, categoria)
        enviarLinhaComoNpc(chat, nodo, linha, opts, contexto, npcInfo)
    end
end

local function dbg(...) end -- se quiser, coloca showMessage aqui

------------------------------------------------------------
-- HTTP WRAPPER
------------------------------------------------------------

local function urlEncode(s)
    s = tostring(s or "")
    s = s:gsub("\n", "\r\n")
    s = s:gsub("([^%w%-%.%_%~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end)
    return s
end

local function imageURLForDisplay(imageUrl)
    imageUrl = cleanText(imageUrl or "")
    if imageUrl == "" then return "" end
    imageUrl = imageURLForSource(imageUrl)
    if not imageUrl:match("^https?://") then return imageUrl end
    local relayPrefix = SAO_NODE_BRIDGE_URL .. "/sao-node/image?url="
    if imageUrl:sub(1, #relayPrefix) == relayPrefix then return imageUrl end
    return relayPrefix .. urlEncode(imageUrl)
end

function imageURLForSource(imageUrl)
    imageUrl = cleanText(imageUrl or "")
    if imageUrl:match("^http://127%.0%.0%.1:3001/api/v1/firecast/images/") then
        return imageUrl:gsub("^http://127%.0%.0%.1:3001/", "http://localhost:3001/")
    end
    return imageUrl
end

function atualizarImagemDaFicha(ficha, nodo)
    local imageControl = ficha and GUI.findControlByName("imgImagem", ficha) or nil
    if imageControl ~= nil then
        pcall(function() imageControl.src = imageURLForDisplay(nodo and nodo.imagemURL or "") end)
    end
end

function agendarAtualizacaoImagemDaFicha(ficha, nodo)
    if ficha == nil then return end
    local function atualizar()
        local box = ficha.box
        local atual = box and box.node or nil
        if atual == nil or atual == nodo then
            atualizarImagemDaFicha(ficha, nodo)
        end
    end
    if type(setTimeout) == "function" then
        pcall(function() setTimeout(atualizar, 1) end)
    else
        atualizar()
    end
end

local function httpRequest(method, url, body, success, fail)
    local req = internet.newHTTPRequest(method, url)
    if req == nil then
        if fail then fail("newHTTPRequest nil", 0, "") end
        return
    end

    local finished = false
    local timeoutId = nil
    local function finishError(err, status, responseText)
        if finished then return end
        finished = true
        if timeoutId ~= nil then pcall(clearTimeout, timeoutId) end
        if fail then fail(err, status or 0, responseText or "") end
    end
    local function finishSuccess(responseText, status)
        if finished then return end
        finished = true
        if timeoutId ~= nil then pcall(clearTimeout, timeoutId) end
        if success then success(responseText or "", status or 0) end
    end

    timeoutId = setTimeout(function()
        if finished then return end
        pcall(function() req:abort() end)
        finishError("timeout", 0, "")
    end, BRIDGE_REQUEST_TIMEOUT_MS)

    req.onResponse = function()
        local status = tonumber(req.status or 0) or 0
        if status < 200 or status >= 300 then
            finishError("HTTP " .. tostring(status), status, req.responseText)
            return
        end
        finishSuccess(req.responseText, status)
    end

    req.onError = function(err)
        local status = tonumber(req.status or 0) or 0
        if status == 0 then
            local statusText = tostring(req.statusText or "")
            local errorText = tostring(err or "")
            status = tonumber(statusText:match("^%s*(%d%d%d)%s")
                or statusText:match("^%s*HTTP/%S+%s+(%d%d%d)")
                or errorText:match("^%s*HTTP/%S+%s+(%d%d%d)")) or 0
        end
        finishError(err, status, req.responseText)
    end

    if method == "POST" then
        req:setRequestHeader("Content-Type", "application/json; charset=utf-8")
    end
    req:send(body or "")
    return req
end

local function httpPOST(url, jsonStr, success, fail)
    return httpRequest("POST", url, jsonStr, success, fail)
end

local function httpGET(url, success, fail)
    return httpRequest("GET", url, "", success, fail)
end

local function extractErroXML(xml)
    if type(xml) ~= "string" then
        return ""
    end

    local codigo = xml:match("<erro[^>]*codigo%s*=%s*\"([^\"]+)\"")
    if codigo ~= nil and codigo ~= "" then
        return cleanText(codigo)
    end

    codigo = xml:match("<erro[^>]*>%s*(.-)%s*</erro>")
    return cleanText(codigo or "")
end

local function mensagemAmigavelGemini(err, status, responseText)
    local codigo = extractErroXML(responseText)
    local textoErro = cleanText(tostring(err or ""))
    local statusNum = tonumber(status or textoErro:match("HTTP%s+(%d+)") or 0) or 0

    if codigo == "prompt_ausente" then
        return "Cole o texto da criatura antes de pedir para a IA montar a ficha."
    end

    if codigo == "gemini_sem_texto" or codigo == "gemini_resposta_vazia" then
        return "O Gemini respondeu, mas nao trouxe uma ficha valida. Tente novamente ou reduza o texto da criatura."
    end

    if codigo == "gemini_sem_xml" or codigo == "xml_incompleto" then
        return "O Gemini respondeu fora do formato esperado. Tente novamente; se persistir, simplifique o texto de entrada."
    end

    if codigo == "gemini_auth" or statusNum == 401 or statusNum == 403 then
        return "A chave do Gemini foi recusada. Verifique a API key no proxy e reinicie o servidor local."
    end

    if codigo == "gemini_quota" or statusNum == 429 then
        return "O limite do Gemini foi atingido agora. Aguarde um pouco e tente novamente."
    end

    if codigo == "gemini_api" then
        return "O Gemini recusou a solicitacao agora. Tente novamente em instantes ou revise o texto da criatura."
    end

    if codigo == "gemini_indisponivel" or statusNum == 503 then
        return "O Gemini esta sobrecarregado no momento. Aguarde alguns instantes e tente novamente."
    end

    if codigo == "gemini_timeout" or statusNum == 504 then
        return "O Gemini demorou demais para responder. Tente novamente com um texto menor."
    end

    if codigo == "gemini_bloqueado" then
        return "O Gemini bloqueou a resposta por seguranca. Revise o texto da criatura e tente novamente."
    end

    if codigo == "proxy_erro" then
        return "O proxy local do Gemini encontrou um problema. Reinicie o proxy e tente novamente."
    end

    if textoErro:find("newHTTPRequest", 1, true) then
        return "Nao consegui iniciar a conexao com o proxy local do Gemini."
    end

    if textoErro:find("HTTP", 1, true) or statusNum >= 500 then
        return "O proxy local do Gemini encontrou um problema. Verifique se ele esta aberto e tente novamente."
    end

    return "Nao consegui falar com o Gemini agora. Verifique o proxy local e tente novamente."
end

local function mensagemAmigavelSaoNode(err, status, responseText)
    local codigo = extractErroXML(responseText)
    local textoErro = cleanText(tostring(err or ""))
    local statusNum = tonumber(status or textoErro:match("HTTP%s+(%d+)") or 0) or 0

    if codigo == "parametros_ausentes" then
        return "Informe a campanha e o ID do monstro no SAO-NODE antes de buscar a ficha."
    end
    if codigo == "sao_node_sem_sessao" then
        return "O proxy local nao tem uma sessao configurada para o SAO-NODE. Configure SAO_NODE_SESSION_COOKIE e reinicie o proxy."
    end
    if codigo == "sao_node_nao_autorizado" or statusNum == 401 or statusNum == 403 then
        return "A sessao do SAO-NODE nao tem permissao de mestre nessa campanha, ou expirou."
    end
    if codigo == "sao_node_monstro_nao_encontrado" or statusNum == 404 then
        return "Nao encontrei esse monstro na campanha informada do SAO-NODE."
    end
    if codigo == "sao_node_erro" or codigo == "sao_node_proxy_erro" then
        return "O SAO-NODE recusou a solicitacao agora. Tente novamente em instantes."
    end
    if textoErro:find("newHTTPRequest", 1, true) then
        return "Nao consegui iniciar a conexao com o proxy local do SAO-NODE."
    end
    if textoErro:find("HTTP", 1, true) or statusNum >= 500 then
        return "O proxy local do SAO-NODE encontrou um problema. Verifique se ele esta aberto e tente novamente."
    end
    return "Nao consegui buscar o monstro no SAO-NODE agora. Verifique o proxy local e tente novamente."
end

------------------------------------------------------------
-- XML PARSER
------------------------------------------------------------

local function extractTag(xml, tag)
    if not xml then return "" end
    local v = xml:match("<" .. tag .. "[^>]*>%s*(.-)%s*</" .. tag .. ">")
    if not v then return "" end
    return xmlDecode(cleanText(v))
end

-- Extracts a payload without collapsing line breaks.  This is used for fields
-- such as originalSheet and the JSON/source text where whitespace is data.
local function extractRawTag(xml, tag)
    if not xml then return "" end
    local v = xml:match("<" .. tag .. "[^>]*>(.-)</" .. tag .. ">")
    if not v then return "" end
    local cdata = v:match("^<!%[CDATA%[(.*)%]%]>$")
    if cdata ~= nil then v = cdata end
    return xmlDecode(v)
end

local function ensureTokenUserData(token)
    if token == nil then
        return nil
    end

    local ok = pcall(function()
        local dl = token:newUserDataLink("deslocamento")
        if dl ~= nil then
            dl:destroy()
        end
    end)

    if not ok then
        return nil
    end

    return token.userData
end

local TOKEN_FIELD_PREFIX = "monsterIA_"
local TOKEN_ATTACKS_FIELD = TOKEN_FIELD_PREFIX .. "ataques"
local TOKEN_ATTACK_COUNT_FIELD = TOKEN_FIELD_PREFIX .. "ataques_qtd"
local TOKEN_NAME_FIELD = TOKEN_FIELD_PREFIX .. "nome"
local TOKEN_AVATAR_FIELD = TOKEN_FIELD_PREFIX .. "avatar"
local TOKEN_STATS_FORMAT_FIELD = TOKEN_FIELD_PREFIX .. "statsFormat"
local TOKEN_MENU_CATEGORIES = {
    {key = "perfil", title = "Perfil", color = "#D0D5DD", itemColor = "#EAECF0"},
    {key = "atributos", title = "Atributos", color = "#F2C94C", itemColor = "#FDE68A"},
    {key = "resistencias", title = "Resistências", color = "#EB5757", itemColor = "#FCA5A5"},
    {key = "pericias", title = "Perícias", color = "#56CCF2", itemColor = "#BAE6FD"},
    {key = "ataques", title = "Ataques", color = "#F2994A", itemColor = "#FDBA74"},
    {key = "habilidades", title = "Habilidades", color = "#BB6BD9", itemColor = "#E9D5FF"},
    {key = "sentidos", title = "Sentidos", color = "#6FCF97", itemColor = "#BBF7D0"},
    {key = "equipamentos", title = "Equipamentos", color = "#A3E635", itemColor = "#D9F99D"}
}
local TOKEN_MENU_ITEM_FIELDS = {
    "nome",
    "texto",
    "tipo",
    "rolagem",
    "quantidade",
    "bonus",
    "dano",
    "alcance",
    "critico",
    "descricao",
    "observacoes",
    "rolagemAtaque",
    "rolagensDano"
}
local TOKEN_ATTACK_LINE_SEPARATOR = "[[MI_ATTACK]]"
local TOKEN_ATTACK_FIELD_SEPARATOR = "[[MI_FIELD]]"
local TOKEN_ATTACK_FIELDS = {
    "nome",
    "quantidade",
    "bonus",
    "dano",
    "tipo",
    "alcance",
    "critico",
    "descricao",
    "observacoes",
    "rolagemAtaque",
    "rolagensDano"
}

local showTokenAttackPopup = nil
local ATTRIBUTE_KEYS = {"for", "des", "con", "int", "sab", "car"}
local SAVE_NAMES = {fort = "Fortitude", ref = "Reflexos", von = "Vontade"}

local function signedNumberText(value)
    return (tostring(value or ""):gsub("−", "-"):gsub("–", "-"):gsub("—", "-"))
end

local function challengeRating(value)
    local text = cleanText(tostring(value or "")):gsub(",", ".")
    local numerator, denominator = text:match("^(%d+)%s*/%s*(%d+)$")
    if numerator and tonumber(denominator) > 0 then return numerator .. "/" .. denominator end
    return tonumber(text)
end

local function cleanMovement(value)
    local text = cleanText(tostring(value or ""))
    while text:lower():match("^deslocamento%s*[: ]") do
        text = text:gsub("^%S-[: ]%s*", "", 1)
    end
    return text
end

local function sheetReference(original, extra, sourceJson)
    local sourceText = signedNumberText(original):lower()
    local notes = signedNumberText(extra)
    local combatText = notes:lower():match("%f[%a]combat:%s*(.-)%s+resources:") or ""
    local attrText = notes:lower():match("%f[%a]attributes:%s*(.-)%s+statsvisibility:") or ""
    local source = {}
    if cleanText(sourceJson or "") ~= "" then
        local ok, decoded = pcall(json.decode, sourceJson)
        if ok and type(decoded) == "table" then source = decoded end
    end
    local function object(value)
        return type(value) == "table" and value or {}
    end

    local statBlock = object(object(source.statBlocks).default)
    local combat = object(statBlock.combat)
    local attributes = object(statBlock.attributes)
    local resources = object(statBlock.resources)
    local library = object(object(source.extensions).tormenta20Library)
    local citation = object(object(library.sources)[1])

    local function number(text, field)
        local value = text:match("%f[%a]" .. field .. "%s*:?%s*([+-]?%s*%d+)")
        return value and tonumber((value:gsub("%s+", "")))
    end

    local function fromSource(value)
        return tonumber(cleanText(signedNumberText(value)):gsub("%s+", ""), 10)
    end

    local function ndFromText(text)
        local pattern = "%f[%a]nd%s*:?%s*"
        return challengeRating(text:match(pattern .. "(%d+%s*/%s*%d+)") or text:match(pattern .. "(%d+[%.,]?%d*)"))
    end

    local book, page = notes:match("Fonte bibliográfica:%s*([^\n]-),%s*p%.%s*(%d+)")
    local result = {
        nd = challengeRating(statBlock.nd) or ndFromText(sourceText) or ndFromText(notes:lower()),
        ca = fromSource(combat.defesa) or number(combatText, "defesa"),
        iniciativa = fromSource(combat.iniciativa) or number(combatText, "iniciativa"),
        percepcao = fromSource(combat.percepcao) or number(combatText, "percepcao"),
        pv = fromSource(resources.pv),
        mana = fromSource(resources.mana or resources.pm),
        deslocamento = cleanMovement(combat.deslocamento or combatText:match("deslocamento:%s*(.-)%s*$")),
        fort = fromSource(combat.fortitude or combat.fort) or number(combatText, "fortitude") or number(sourceText, "fort"),
        ref = fromSource(combat.reflexos or combat.ref) or number(combatText, "reflexos") or number(sourceText, "ref"),
        von = fromSource(combat.vontade or combat.von) or number(combatText, "vontade") or number(sourceText, "von"),
        book = citation.book or book,
        page = tonumber(citation.page or page),
        attributes = {},
        saoNodeDump = combatText ~= "" and notes:find("statsVisibility:", 1, true) ~= nil
    }

    local printedAttributes = sourceText:match("%f[%a](for%s+[+-]?%d+[^\n]*)") or ""
    for _, key in ipairs(ATTRIBUTE_KEYS) do
        result.attributes[key] = fromSource(attributes[key]) or number(attrText, key) or number(printedAttributes, key)
    end

    for _, value in ipairs(object(source.components)) do
        local component = object(value)
        local trait = object(component.data)
        if component.kind == "trait" and normalize(tostring(trait.name or "")) == "sentidos" then
            result.sentidos = cleanText(trait.description or "")
            break
        end
    end
    if result.sentidos == nil and result.saoNodeDump then
        result.sentidos = notes:match("Sentidos%s+Descrição:%s*(.-)%s+INFORMAÇÕES ADICIONAIS")
    end
    return result
end

local KNOWN_DAMAGE_TYPES = {
    "Eletricidade",
    "Perfuracao",
    "PerfuraÃ§Ã£o",
    "Essencia",
    "EssÃªncia",
    "Impacto",
    "Corte",
    "Fogo",
    "Frio",
    "Acido",
    "Ãcido",
    "Veneno",
    "Sonico",
    "SÃ´nico",
    "Mental",
    "Trevas",
    "Luz"
}

local function readDiceExpression(text, start)
    local first, last = text:find("^%d+[dD]%d+", start)
    if first == nil then return nil end

    while true do
        local _, termEnd = text:find("^%s*[+-]%s*%d+[dD]%d+", last + 1)
        if termEnd == nil then
            _, termEnd = text:find("^%s*[+-]%s*%d+", last + 1)
        end
        if termEnd == nil then break end
        last = termEnd
    end

    return text:sub(first, last):gsub("%s+", ""):lower(), last
end

local function normalizeRollExpression(expr)
    local text = cleanText(expr or ""):gsub("−", "-")
    local roll, last = readDiceExpression(text, 1)
    return last == #text and roll or ""
end

local function parseBonusNumber(bonus)
    local texto = cleanText(signedNumberText(bonus))
    local numero = texto:match("([+-]?%d+)")

    return tonumber(numero) or 0
end

local function buildAttackRoll(bonus)
    local value = parseBonusNumber(bonus)
    return value == 0 and "1d20" or string.format("1d20%+d", value)
end

local function extractDamageRolls(texto)
    local rolls = {}
    local base = cleanText(texto or ""):gsub("−", "-")
    local start = base:find("%d+[dD]%d+")

    while start ~= nil do
        local roll, last = readDiceExpression(base, start)
        rolls[#rolls + 1] = roll
        start = base:find("%d+[dD]%d+", last + 1)
    end

    if #rolls == 0 and base:match("^%d+$") then rolls[1] = base end
    return rolls
end

local function encodeDamageRolls(rolls)
    return table.concat(rolls or {}, ";")
end

local function decodeDamageRolls(texto)
    local rolls = {}
    local base = cleanText(texto or "")

    for roll in base:gmatch("([^;]+)") do
        local normalized = roll:match("^%s*(%d+)%s*$") or normalizeRollExpression(roll)
        if normalized ~= "" then
            rolls[#rolls + 1] = normalized
        end
    end

    return rolls
end

local function attackCriticalValues(text)
    local compact = cleanText(text):gsub("%s+", ""):lower()
    local margem, multiplicador = compact:match("^(%d+)/x(%d+)$")
    if margem == nil then margem, multiplicador = compact:match("^(%d+)/(%d+)x$") end
    margem = tonumber(margem or compact:match("^(%d+)$") or compact:match("^(%d+)%-20$"))
    multiplicador = tonumber(multiplicador or compact:match("^x(%d+)$") or compact:match("^(%d+)x$"))
    if compact ~= "" and margem == nil and multiplicador == nil then return nil end
    if margem ~= nil and (margem < 2 or margem > 20) then return nil end
    if multiplicador ~= nil and (multiplicador < 2 or multiplicador > 99) then return nil end
    return margem or 20, multiplicador or 2
end

local function prepareAttackRollFields(atk)
    if type(atk) ~= "table" then
        return atk
    end

    atk.bonus = cleanText(atk.bonus or ""):gsub("%s+", "")
    atk.dano = cleanText(atk.dano or "")
    atk.critico = cleanText(atk.critico or "")
    local dano, critico = atk.dano:match("^(.-)%s*,%s*(.+)$")
    if critico ~= nil and attackCriticalValues(critico) ~= nil then
        atk.dano = dano
        if atk.critico == "" then atk.critico = critico end
    end

    if cleanText(atk.rolagemAtaque or "") == "" then
        atk.rolagemAtaque = buildAttackRoll(atk.bonus)
    else
        atk.rolagemAtaque = normalizeRollExpression(atk.rolagemAtaque)
    end

    local danos = extractDamageRolls(atk.dano)
    if #danos == 0 then
        danos = decodeDamageRolls(atk.rolagensDano or "")
    end

    atk.rolagensDano = encodeDamageRolls(danos)

    return atk
end

local function attackDamageRolls(atk, critical)
    local rolls = decodeDamageRolls(atk.rolagensDano)
    if not critical then
        if #rolls == 0 and atk.dano ~= "" then rolls[1] = atk.dano end
        return rolls
    end

    local threat, multiplier = attackCriticalValues(atk.critico)
    if threat == nil or rolls[1] == nil then return {} end
    local damage, replaced = rolls[1]:gsub("^(%d+)d", function(count)
        return tostring(tonumber(count) * multiplier) .. "d"
    end)
    if replaced == 0 then return {} end
    rolls[1] = damage
    return rolls, threat
end

local function prepareTokenUserDataFields(token, fields)
    if token == nil then
        return false
    end

    return pcall(function()
        for _, field in ipairs(fields or {}) do
            local dl = token:newUserDataLink(field)
            if dl ~= nil then
                dl:destroy()
            end
        end
    end)
end

local function tokenAttackField(index, field)
    return TOKEN_FIELD_PREFIX .. "ataque_" .. tostring(index) .. "_" .. field
end

local function tokenMenuCountField(categoryKey)
    return TOKEN_FIELD_PREFIX .. "menu_" .. categoryKey .. "_qtd"
end

local function tokenMenuField(categoryKey, index, field)
    return TOKEN_FIELD_PREFIX .. "menu_" .. categoryKey .. "_" .. tostring(index) .. "_" .. field
end

local function buildTokenAttackUserDataFields(count)
    local fields = {TOKEN_ATTACKS_FIELD, TOKEN_ATTACK_COUNT_FIELD}

    for i = 1, count do
        for _, field in ipairs(TOKEN_ATTACK_FIELDS) do
            fields[#fields + 1] = tokenAttackField(i, field)
        end
    end

    return fields
end

local function buildTokenMenuUserDataFields(categories)
    local fields = {TOKEN_STATS_FORMAT_FIELD}

    for _, def in ipairs(TOKEN_MENU_CATEGORIES) do
        local items = categories and categories[def.key] or {}
        fields[#fields + 1] = tokenMenuCountField(def.key)

        for i = 1, #(items or {}) do
            for _, field in ipairs(TOKEN_MENU_ITEM_FIELDS) do
                fields[#fields + 1] = tokenMenuField(def.key, i, field)
            end
        end
    end

    return fields
end

local function safeTokenUserData(token)
    if token == nil then
        return nil
    end

    local ok, userData = pcall(function()
        return token.userData
    end)

    if ok and type(userData) == "table" then
        return userData
    end

    return nil
end

local function normalizeAttackForToken(atk)
    if type(atk) ~= "table" then
        return nil
    end

    local nome = cleanText(atk.nome or "")

    if nome == "" then
        return nil
    end

    return prepareAttackRollFields({
        nome = nome,
        quantidade = cleanText(atk.quantidade or ""),
        bonus = cleanText(atk.bonus or ""),
        dano = cleanText(atk.dano or ""),
        tipo = cleanText(atk.tipo or ""),
        alcance = cleanText(atk.alcance or ""),
        critico = cleanText(atk.critico or ""),
        descricao = cleanText(atk.descricao or ""),
        observacoes = cleanText(atk.observacoes or ""),
        rolagemAtaque = cleanText(atk.rolagemAtaque or ""),
        rolagensDano = cleanText(atk.rolagensDano or "")
    })
end

local function attackIdentity(atk)
    local fields = {
        "nome",
        "bonus",
        "dano",
        "critico",
        "tipo",
        "alcance",
        "descricao",
        "observacoes",
        "rolagemAtaque",
        "rolagensDano"
    }
    local values = {}

    for _, field in ipairs(fields) do
        values[#values + 1] = normalize(atk[field] or "")
    end

    return table.concat(values, "\31")
end

local function numericAttackQuantity(atk)
    local quantidade = cleanText(atk.quantidade or "")
    local numero = quantidade:match("^[xX]?(%d+)$")

    return tonumber(numero)
end

local function attackDisplayName(atk)
    local quantity = numericAttackQuantity(atk)
    local name = cleanText(atk.nome or "")
    return quantity and quantity > 1 and (quantity .. "× " .. name) or name
end

local function attackBonusLabel(atk)
    local bonus = parseBonusNumber(atk.bonus)
    return string.format("Ataque %+d", bonus)
end

local function attackActions(atk)
    local actions = {{kind = "attack", text = attackBonusLabel(atk)}}
    local rolls = attackDamageRolls(atk, false)
    if #rolls > 0 then
        actions[#actions + 1] = {kind = "damage", text = "Dano " .. table.concat(rolls, " / ")}
    end
    local critical, threat = attackDamageRolls(atk, true)
    if #critical > 0 then
        local label = threat < 20 and ("Crítico " .. threat .. "+") or "Crítico"
        actions[#actions + 1] = {kind = "critical", text = label}
    end
    return actions
end

-- Keep one clickable item per attack definition.  The quantity belongs to the
-- attack definition and must never multiply its damage rolls when clicked.
local function groupTokenAttacks(ataques)
    local grouped = {}
    local indexes = {}
    local occurrenceCounts = {}

    for _, rawAttack in ipairs(ataques or {}) do
        local ataque = normalizeAttackForToken(rawAttack)

        if ataque ~= nil then
            local key = attackIdentity(ataque)
            local index = indexes[key]

            if index == nil then
                ataque.quantidade = cleanText(ataque.quantidade or "")
                grouped[#grouped + 1] = ataque
                indexes[key] = #grouped
                occurrenceCounts[key] = numericAttackQuantity(ataque) or 1
            else
                local atual = grouped[index]
                local atualQuantidade = numericAttackQuantity(atual)
                local novaQuantidade = numericAttackQuantity(ataque)
                occurrenceCounts[key] = occurrenceCounts[key] + (novaQuantidade or 1)

                if atualQuantidade ~= nil or novaQuantidade ~= nil then
                    atual.quantidade = tostring(occurrenceCounts[key])
                elseif occurrenceCounts[key] > 1 then
                    atual.quantidade = tostring(occurrenceCounts[key])
                end
            end
        end
    end

    return grouped
end

local function splitTokenAttackLine(line)
    local fields = {}
    local inicio = 1

    while true do
        local pos = line:find(TOKEN_ATTACK_FIELD_SEPARATOR, inicio, true)

        if pos == nil then
            fields[#fields + 1] = line:sub(inicio)
            break
        end

        fields[#fields + 1] = line:sub(inicio, pos - 1)
        inicio = pos + 1
    end

    return fields
end

local function encodeTokenAttacks(ataques)
    local linhas = {}

    for _, atk in ipairs(ataques or {}) do
        local campos = {}

        for _, campo in ipairs(TOKEN_ATTACK_FIELDS) do
            campos[#campos + 1] = cleanText(atk[campo] or "")
        end

        linhas[#linhas + 1] = table.concat(campos, TOKEN_ATTACK_FIELD_SEPARATOR)
    end

    return table.concat(linhas, TOKEN_ATTACK_LINE_SEPARATOR)
end

local function decodeTokenAttacks(raw)
    local ataques = {}

    if type(raw) ~= "string" or raw == "" then
        return ataques
    end

    local inicio = 1

    while inicio <= #raw do
        local pos = raw:find(TOKEN_ATTACK_LINE_SEPARATOR, inicio, true)
        local linha = nil

        if pos == nil then
            linha = raw:sub(inicio)
            inicio = #raw + 1
        else
            linha = raw:sub(inicio, pos - 1)
            inicio = pos + 1
        end

        local campos = splitTokenAttackLine(linha)
        local atk = {}

        for i, campo in ipairs(TOKEN_ATTACK_FIELDS) do
            atk[campo] = campos[i] or ""
        end

        local ataque = normalizeAttackForToken(atk)
        if ataque ~= nil then
            ataques[#ataques + 1] = ataque
        end
    end

    return groupTokenAttacks(ataques)
end

local function writeTokenAttacksToUserData(token, userData, ataques)
    if type(userData) ~= "table" then
        return
    end

    ataques = groupTokenAttacks(ataques or {})

    prepareTokenUserDataFields(token, buildTokenAttackUserDataFields(#ataques))

    userData[TOKEN_ATTACK_COUNT_FIELD] = tostring(#ataques)
    -- Keep the compact encoded representation for tokens created by an older
    -- version of the plugin. The indexed fields below are the primary format,
    -- while this value lets the current menu upgrade an existing token.
    userData[TOKEN_ATTACKS_FIELD] = encodeTokenAttacks(ataques)

    for i, atk in ipairs(ataques) do
        local ataque = normalizeAttackForToken(atk)

        if ataque ~= nil then
            for _, field in ipairs(TOKEN_ATTACK_FIELDS) do
                userData[tokenAttackField(i, field)] = cleanText(ataque[field] or "")
            end
        end
    end
end

local function readTokenAttacksFromUserDataFields(userData)
    local ataques = {}

    if type(userData) ~= "table" then
        return ataques
    end

    local count = tonumber(userData[TOKEN_ATTACK_COUNT_FIELD] or 0) or 0

    for i = 1, count do
        local atk = {}

        for _, field in ipairs(TOKEN_ATTACK_FIELDS) do
            atk[field] = userData[tokenAttackField(i, field)] or ""
        end

        local ataque = normalizeAttackForToken(atk)
        if ataque ~= nil then
            ataques[#ataques + 1] = ataque
        end
    end

    return groupTokenAttacks(ataques)
end

local function normalizeMenuItem(item)
    if type(item) ~= "table" then
        return nil
    end

    local nome = cleanText(repairImportedText(item.nome or item.texto or ""))
    local texto = trimMultiline(repairImportedText(item.texto or ""))

    if (nome == "" and texto == "") or normalize(nome):match("^nenhuma?s?$") or normalize(texto):match("^nenhuma?s?$") then
        return nil
    end

    local normalized = {}

    for _, field in ipairs(TOKEN_MENU_ITEM_FIELDS) do
        normalized[field] = cleanText(repairImportedText(item[field] or ""))
    end

    normalized.nome = nome
    normalized.texto = texto ~= "" and texto or nome

    return normalized
end

local function addMenuItem(list, item)
    local normalized = normalizeMenuItem(item)

    if normalized ~= nil then
        list[#list + 1] = normalized
    end
end

local function writeTokenMenuCategoriesToUserData(token, userData, categories)
    if type(userData) ~= "table" then
        return
    end

    prepareTokenUserDataFields(token, buildTokenMenuUserDataFields(categories))
    userData[TOKEN_STATS_FORMAT_FIELD] = "2"

    for _, def in ipairs(TOKEN_MENU_CATEGORIES) do
        local items = categories and categories[def.key] or {}

        userData[tokenMenuCountField(def.key)] = tostring(#items)

        for i, item in ipairs(items) do
            local normalized = normalizeMenuItem(item)

            if normalized ~= nil then
                for _, field in ipairs(TOKEN_MENU_ITEM_FIELDS) do
                    userData[tokenMenuField(def.key, i, field)] = normalized[field] or ""
                end
            end
        end
    end
end

local function readTokenMenuCategoriesFromUserData(userData)
    local categories = {}

    if type(userData) ~= "table" then
        return categories
    end

    for _, def in ipairs(TOKEN_MENU_CATEGORIES) do
        local items = {}
        local count = tonumber(userData[tokenMenuCountField(def.key)] or 0) or 0

        for i = 1, count do
            local item = {}

            for _, field in ipairs(TOKEN_MENU_ITEM_FIELDS) do
                item[field] = userData[tokenMenuField(def.key, i, field)] or ""
            end

            addMenuItem(items, item)
        end

        if #items > 0 then
            categories[def.key] = items
        end
    end

    -- Tokens generated before the menu fields were introduced only contain
    -- the encoded attack payload. Read it as a compatibility path so the
    -- middle-button menu still rolls damage until the token is regenerated.
    if #(categories.ataques or {}) == 0 then
        local ataques = readTokenAttacksFromUserDataFields(userData)
        if #ataques == 0 then
            ataques = decodeTokenAttacks(userData[TOKEN_ATTACKS_FIELD] or "")
        end
        if #ataques > 0 then categories.ataques = ataques end
    end

    return categories, userData[TOKEN_STATS_FORMAT_FIELD] ~= "2"
end

local function parseAttackFromTextItem(itemText)
    local texto = cleanText(itemText or "")

    if texto == "" then
        return nil
    end

    local bonusStart, bonusEnd = texto:find("[+-]%s*%d+")
    local danoStart, danoEnd = texto:find("%d+[dD]%d+%s*[%+%-]?%s*%d*")
    local quantidade = texto:match("[xX](%d+)")
    local bonus = ""
    local dano = ""
    local tipo = ""
    local critico = ""
    local nome = texto

    if bonusStart ~= nil then
        bonus = cleanText(texto:sub(bonusStart, bonusEnd):gsub("%s+", ""))
        nome = cleanText(texto:sub(1, bonusStart - 1))
    elseif danoStart ~= nil then
        nome = cleanText(texto:sub(1, danoStart - 1))
    end

    if danoStart ~= nil then
        dano = cleanText(texto:sub(danoStart, danoEnd):gsub("%s+", ""))
        local sufixo = cleanText(texto:sub(danoEnd + 1))
        sufixo = sufixo:gsub("^[,;]%s*", ""):gsub("[%.%)]+%s*$", "")

        local critStart, critEnd = sufixo:find("[,;]%s*%d+[%w/xX]*%s*$")
        if critStart ~= nil then
            critico = sufixo:sub(critStart):match("%d+[%w/xX]*") or ""
            tipo = cleanText(sufixo:sub(1, critStart - 1))
        else
            local leadingCritStart, leadingCritEnd = sufixo:find("^%d+[%w/xX]*")
            if leadingCritStart ~= nil then
                critico = sufixo:sub(leadingCritStart, leadingCritEnd)
                tipo = cleanText(sufixo:sub(leadingCritEnd + 1):gsub("^[,;]%s*", ""))
            else
                tipo = sufixo
            end
        end
    end

    nome = cleanText(nome:gsub("%s+[xX]%d+%s*$", ""))

    if nome == "" then
        nome = texto
    end

    return normalizeAttackForToken({
        nome = nome,
        quantidade = quantidade or "",
        bonus = bonus,
        dano = dano,
        tipo = tipo,
        critico = critico,
        alcance = "",
        descricao = "",
        observacoes = ""
    })
end

local function extractLeadingDamageType(texto)
    local base = cleanText(texto or "")

    if base == "" then
        return "", ""
    end

    local lower = normalize(base)

    for _, tipo in ipairs(KNOWN_DAMAGE_TYPES) do
        local tipoNorm = normalize(tipo)

        if lower:sub(1, #tipoNorm) == tipoNorm then
            return tipo, cleanText(base:sub(#tipo + 1))
        end
    end

    return "", base
end

local function parseAttackSequenceFromText(texto)
    local ataques = {}
    local restante = cleanText(texto or "")
    local guard = 0

    while restante ~= "" and guard < 20 do
        guard = guard + 1

        local nome, quantidade, sinal, bonusDano, danoResto, depois =
            restante:match("^(.-)%s*[xX]?(%d+)%s*([+-])(%d+)([dD]%d+%s*[%+%-]?%s*%d*)%s*(.*)$")
        local bonus = nil
        local dano = nil

        if nome ~= nil and bonusDano ~= nil and #bonusDano > 1 then
            bonus = sinal .. bonusDano:sub(1, #bonusDano - 1)
            dano = bonusDano:sub(#bonusDano) .. danoResto
        else
            nome, quantidade, bonus, dano, depois =
                restante:match("^(.-)%s*[xX]?(%d+)%s*([+-]%s*%d+).-(%d+[dD]%d+%s*[%+%-]?%s*%d*)%s*(.*)$")
        end

        if nome == nil then
            nome, bonus, dano, depois =
                restante:match("^(.-)%s+([+-]%s*%d+).-(%d+[dD]%d+%s*[%+%-]?%s*%d*)%s*(.*)$")
            quantidade = ""
        end

        if nome == nil then
            local ataque = parseAttackFromTextItem(restante)
            if ataque ~= nil then
                ataques[#ataques + 1] = ataque
            end
            break
        end

        local tipo, proximo = extractLeadingDamageType(depois)
        local ataque = normalizeAttackForToken({
            nome = nome,
            quantidade = quantidade or "",
            bonus = cleanText((bonus or ""):gsub("%s+", "")),
            dano = cleanText((dano or ""):gsub("%s+", "")),
            tipo = tipo,
            alcance = "",
            critico = "",
            descricao = "",
            observacoes = ""
        })

        if ataque ~= nil then
            ataques[#ataques + 1] = ataque
        end

        if proximo == "" or proximo == restante then
            break
        end

        restante = proximo
    end

    return groupTokenAttacks(ataques)
end

local function parseAttacksFromText(texto)
    local ataques = {}
    local base = cleanText(texto or "")

    if base == "" then
        return ataques
    end

    base = base:gsub("%s*[|;]%s*", "\n")

    for itemText in base:gmatch("([^\n]+)") do
        local lista = parseAttackSequenceFromText(itemText)

        for _, ataque in ipairs(lista) do
            ataques[#ataques + 1] = ataque
        end
    end

    return ataques
end

local function buildTokenAttackPayload(nodo)
    local data = nil

    if nodo ~= nil then
        if cleanText(nodo.xmlCriatura or "") ~= "" and rebuildDataIAFromXML ~= nil then
            data = rebuildDataIAFromXML(nodo)
        end

        if type(data) ~= "table" then
            data = nodo.dataIA
        end

        if type(data) ~= "table" then
            local ataquesNode = decodeTokenAttacks(nodo[TOKEN_ATTACKS_FIELD] or "")
            if #ataquesNode > 0 then
                return ataquesNode
            end
        end
    end

    local ataques = {}

    if type(data) == "table" then
        for _, atk in ipairs(data.ataques or {}) do
            local ataque = normalizeAttackForToken(atk)
            if ataque ~= nil then
                if ataque.rolagensDano == "" and ataque.nome:match("%d+[dD]%d+") then
                    local reparsed = parseAttacksFromText(ataque.nome)

                    for _, ataqueReparsed in ipairs(reparsed) do
                        ataques[#ataques + 1] = ataqueReparsed
                    end
                else
                    ataques[#ataques + 1] = ataque
                end
            end
        end
    end

    if #ataques == 0 and nodo ~= nil then
        ataques = parseAttacksFromText(nodo.ataques_texto or "")
    end

    return groupTokenAttacks(ataques)
end

local function splitTokenTextList(texto, splitCommas)
    local res = {}
    local base = cleanText(texto or "")

    if base == "" then
        return res
    end

    base = base:gsub("%s*[|;]%s*", "\n")

    if splitCommas then
        base = base:gsub("%s*,%s*", "\n")
    end

    for item in base:gmatch("([^\n]+)") do
        item = cleanText(item)

        if item ~= "" and normalize(item) ~= "nenhum" then
            res[#res + 1] = item
        end
    end

    return res
end

local function resolveDataForTokenPayload(nodo)
    if nodo == nil then
        return nil
    end

    if cleanText(nodo.xmlCriatura or "") ~= "" and rebuildDataIAFromXML ~= nil then
        return rebuildDataIAFromXML(nodo)
    end

    if type(nodo.dataIA) == "table" then
        return nodo.dataIA
    end

    return nil
end

local function rollFromTrailingBonus(texto)
    local bonus = cleanText(texto or ""):match("([+-]?%d+)%s*[%.;,:]?$")

    if bonus == nil then
        return ""
    end

    return buildAttackRoll(bonus)
end

local function buildTokenMenuCategories(nodo, ataques)
    local data = resolveDataForTokenPayload(nodo) or {}
    local categories = {
        perfil = {},
        atributos = {},
        resistencias = {},
        pericias = {},
        ataques = {},
        habilidades = {},
        sentidos = {},
        equipamentos = {}
    }

    local function addScalar(categoryKey, label, value)
        local text = trimMultiline(tostring(value or ""))

        if text ~= "" and normalize(text) ~= "nenhum" then
            addMenuItem(categories[categoryKey], {nome = label, texto = label .. ": " .. text})
        end
    end

    local function listOrFallback(values, fallback)
        if type(values) == "table" and #values > 0 then
            return values
        end
        return fallback or {}
    end

    local function equipmentDisplayText(value, seen)
        if type(value) == "string" or type(value) == "number" then
            return cleanText(value)
        end

        if type(value) ~= "table" then
            return ""
        end

        seen = seen or {}
        if seen[value] then return "" end
        seen[value] = true

        for _, field in ipairs({"nome", "name", "descricao", "description", "item", "objeto", "arma", "armadura", "mineral", "cor"}) do
            local text = equipmentDisplayText(value[field], seen)
            if text ~= "" then return text end
        end

        return ""
    end

    local function findNamedBonus(items, name)
        for _, item in ipairs(items or {}) do
            local texto = cleanText(item or "")
            if normalize(texto):find(name, 1, true) ~= nil then
                local bonus = texto:match("([+-]?%d+)%s*[%.;,:]?$")
                if bonus ~= nil then
                    return tonumber(bonus)
                end
            end
        end
        return nil
    end

    if nodo ~= nil then
        local periciasItens = listOrFallback(data.pericias, splitTokenTextList(nodo.pericias_texto, true))
        local sentidosItens = listOrFallback(data.sentidos, splitTokenTextList(nodo.sentidos, true))

        addScalar("perfil", "Nome", nodo.nome or data.nome or "")
        addScalar("perfil", "ND", tostring(nodo.nd or data.nd or ""))
        addScalar("perfil", "Tipo", nodo.tipo or data.tipo or "")
        addScalar("perfil", "Tamanho", nodo.tamanho or data.tamanho or "")
        addScalar("perfil", "PV", tostring(nodo.pv or data.pv or ""))
        addScalar("perfil", "Mana", tostring(nodo.mana or data.mana or ""))
        addScalar("perfil", "Defesa", tostring(nodo.ca or data.ca or ""))
        addScalar("perfil", "Deslocamento", nodo.deslocamento or data.deslocamento or "")
        addScalar("perfil", "Descrição", nodo.descricao or data.descricao or "")
        addScalar("perfil", "Dados adicionais", nodo.dadosAdicionais or data.dadosAdicionais or "")
        local original = trimMultiline(nodo.originalSheet or data.originalSheet or "")
        if original == "" then original = trimMultiline(nodo.textoBrutoIA or "") end
        addScalar("perfil", "Texto original", original)
        local reference = data.reference or sheetReference(original, nodo.dadosAdicionais, nodo.saoNodeSourceJson)
        if reference.book and reference.page then
            addScalar("perfil", "Fonte", reference.book .. ", p. " .. tostring(reference.page))
        end

        local iniciativaTexto = findNamedBonus(periciasItens, "iniciativa")
        local percepcaoSentido = findNamedBonus(sentidosItens, "percep")
        local percepcaoPericia = findNamedBonus(periciasItens, "percep")
        local iniciativa = iniciativaTexto or tonumber(nodo.iniciativa or data.iniciativa)
        local percepcao = percepcaoSentido or percepcaoPericia
            or tonumber(nodo.percepcao or data.percepcao)

        if iniciativa == 0 and iniciativaTexto == nil then
            iniciativa = nil
        end

        if percepcao == 0
            and percepcaoSentido == nil
            and percepcaoPericia == nil then
            percepcao = nil
        end

        if tonumber(iniciativa) ~= nil then
            addMenuItem(categories.perfil, {
                nome = "Iniciativa " .. tostring(iniciativa),
                texto = "Iniciativa " .. tostring(iniciativa),
                rolagem = buildAttackRoll(iniciativa),
                tipo = "iniciativa"
            })
        end

        if tonumber(percepcao) ~= nil then
            addMenuItem(categories.perfil, {
                nome = "Percepção " .. tostring(percepcao),
                texto = "Percepção " .. tostring(percepcao),
                rolagem = buildAttackRoll(percepcao),
                tipo = "percepcao"
            })
        end

        local attrs = {
            {"FOR", nodo.att_for or (data.atributos and data.atributos["for"])},
            {"DES", nodo.att_des or (data.atributos and data.atributos["des"])},
            {"CON", nodo.att_con or (data.atributos and data.atributos["con"])},
            {"INT", nodo.att_int or (data.atributos and data.atributos["int"])},
            {"SAB", nodo.att_sab or (data.atributos and data.atributos["sab"])},
            {"CAR", nodo.att_car or (data.atributos and data.atributos["car"])}
        }

        for _, attr in ipairs(attrs) do
            local valor = tonumber(attr[2])
            if valor ~= nil then
                addMenuItem(categories.atributos, {
                    nome = attr[1] .. " " .. tostring(valor),
                    texto = attr[1] .. ": " .. tostring(valor),
                    rolagem = buildAttackRoll(valor)
                })
            end
        end

        local saves = {
            {"Fortitude", nodo.res_fort or data.fort},
            {"Reflexos", nodo.res_ref or data.ref},
            {"Vontade", nodo.res_von or data.von}
        }

        for _, save in ipairs(saves) do
            local valor = tonumber(save[2])
            if valor ~= nil then
                addMenuItem(categories.resistencias, {
                    nome = save[1] .. " " .. tostring(valor),
                    texto = save[1] .. ": " .. tostring(valor),
                    rolagem = buildAttackRoll(valor)
                })
            end
        end

        for _, item in ipairs(listOrFallback(data.resistencias, splitTokenTextList(nodo.resistencias_texto, true))) do
            addMenuItem(categories.resistencias, {nome = item, texto = item, tipo = "resistencia"})
        end

        for _, item in ipairs(listOrFallback(data.imunidades, splitTokenTextList(nodo.imunidades_texto, true))) do
            addMenuItem(categories.resistencias, {nome = "Imunidade: " .. item, texto = item, tipo = "imunidade"})
        end

        for _, item in ipairs(periciasItens) do
            local itemNormalizado = normalize(item)
            if itemNormalizado:find("inici", 1, true) == nil
                and itemNormalizado:find("percep", 1, true) == nil then
                addMenuItem(categories.pericias, {nome = item, texto = item, rolagem = rollFromTrailingBonus(item)})
            end
        end

        for _, atk in ipairs(groupTokenAttacks(ataques or {})) do
            addMenuItem(categories.ataques, atk)
        end

        if type(data.habilidades) == "table" and #data.habilidades > 0 then
            for _, hab in ipairs(data.habilidades) do
                addMenuItem(categories.habilidades, {
                    nome = hab.nome or "",
                    texto = hab.texto or hab.descricao or hab.nome or "",
                    tipo = hab.tipo or "",
                    descricao = hab.descricao or "",
                    observacoes = hab.observacoes or "",
                    rolagem = hab.rolagem or rollFromTrailingBonus(hab.texto or hab.descricao or hab.nome or "")
                })
            end
        else
            for _, item in ipairs(splitTokenTextList(nodo.habilidades_texto, false)) do
                addMenuItem(categories.habilidades, {nome = item, texto = item})
            end
        end

        for _, magia in ipairs(listOrFallback(data.magias, splitTokenTextList(nodo.magias_texto, false))) do
            if type(magia) == "table" then
                addMenuItem(categories.habilidades, {
                    nome = magia.nome or "",
                    texto = magia.texto or magia.descricao or magia.nome or "",
                    tipo = "magia",
                    descricao = magia.descricao or magia.observacoes or "",
                    observacoes = magia.observacoes or "",
                    rolagem = magia.rolagem or rollFromTrailingBonus(magia.texto or magia.descricao or "")
                })
            else
                addMenuItem(categories.habilidades, {nome = magia, texto = magia, tipo = "magia"})
            end
        end

        for _, item in ipairs(sentidosItens) do
            if normalize(item) ~= "sentidos" and normalize(item):find("percep", 1, true) == nil then
                addMenuItem(categories.sentidos, {nome = item, texto = item})
            end
        end

        for _, item in ipairs(listOrFallback(data.equipamentos, splitTokenTextList(nodo.equipamentos, true))) do
            local equipamento = equipmentDisplayText(item)
            if equipamento ~= "" then
                addMenuItem(categories.equipamentos, {nome = equipamento, texto = equipamento})
            end
        end

        local tesouro = cleanText(nodo.tesouro or data.tesouro or "")
        if tesouro ~= "" and normalize(tesouro) ~= "nenhum" then
            addMenuItem(categories.equipamentos, {
                nome = "Tesouro",
                texto = "Tesouro " .. tesouro,
                tipo = "tesouro"
            })
        end
    end

    return categories
end

local function readTokenAttacks(token)
    local userData = safeTokenUserData(token)

    if userData == nil then
        return {}
    end

    return readTokenAttacksFromUserDataFields(userData)
end

local function getTokenNpcInfo(token)
    local userData = safeTokenUserData(token) or {}
    local nome = cleanText(repairImportedText(userData[TOKEN_NAME_FIELD] or ""))
    local avatar = cleanText(userData[TOKEN_AVATAR_FIELD] or "")

    if nome == "" and token ~= nil then
        nome = cleanText(token.name or "")
    end

    return {
        name = nome ~= "" and nome or "Criatura",
        avatar = avatar
    }
end

local function findSelectedToken()
    local scenes = SceneLib.getLoadedScenes() or {}

    for _, scene in ipairs(scenes) do
        local items = scene.items
        local selection = items and items.selection or nil

        for _, item in ipairs(selection or {}) do
            if item ~= nil and item.isObjectAlive and item:isType("token") then
                return item
            end
        end
    end

    return nil
end

local function buildFichaSavePayload(nodo)
    return {
        nome = nodo.nome or "",
        nd = challengeRating(nodo.nd) or 0,
        tipo = nodo.tipo or "",
        tamanho = nodo.tamanho or "",
        descricao = nodo.descricao or "",
        pv = tonumber(nodo.pv) or 0,
        mana = tonumber(nodo.mana) or 0,
        defesa = tonumber(nodo.ca) or 0,
        iniciativa = tonumber(nodo.iniciativa) or 0,
        percepcao = tonumber(nodo.percepcao) or 0,
        deslocamento = nodo.deslocamento or "",
        tesouro = nodo.tesouro or "",
        att_for = tonumber(nodo.att_for) or 0,
        att_des = tonumber(nodo.att_des) or 0,
        att_con = tonumber(nodo.att_con) or 0,
        att_int = tonumber(nodo.att_int) or 0,
        att_sab = tonumber(nodo.att_sab) or 0,
        att_car = tonumber(nodo.att_car) or 0,
        res_fort = tonumber(nodo.res_fort) or 0,
        res_ref = tonumber(nodo.res_ref) or 0,
        res_von = tonumber(nodo.res_von) or 0,
        equipamentos = nodo.equipamentos or "",
        sentidos = nodo.sentidos or "",
        pericias_texto = nodo.pericias_texto or "",
        resistencias_texto = nodo.resistencias_texto or "",
        imunidades_texto = nodo.imunidades_texto or "",
        ataques_texto = nodo.ataques_texto or "",
        habilidades_texto = nodo.habilidades_texto or "",
        magias_texto = nodo.magias_texto or "",
        originalSheet = nodo.originalSheet or "",
        dadosAdicionais = nodo.dadosAdicionais or "",
        saoNodeSourceJson = nodo.saoNodeSourceJson or "",
        monsterIA_ataques = nodo[TOKEN_ATTACKS_FIELD] or "",
        comoJogar = nodo.comoJogar or "",
        textoBrutoIA = nodo.textoBrutoIA or "",
        xmlCriatura = nodo.xmlCriatura or "",
        imagemURL = nodo.imagemURL or ""
    }
end

function salvarFichaLocalmente(nodo)
    if nodo == nil then
        showMessage("Nenhuma ficha selecionada.")
        return
    end

    local body = json.encode({ ficha = buildFichaSavePayload(nodo) })

    httpPOST(
        "http://127.0.0.1:7000/save-ficha",
        body,
        function(responseText)
            local ok, payload = pcall(function() return json.decode(responseText) end)

            if ok and type(payload) == "table" and payload.ok then
                showMessage("Ficha salva em: " .. tostring(payload.fileName or payload.filePath or "saved-fichas"))
            else
                showMessage("Ficha salva, mas a resposta do proxy foi inesperada.")
            end
        end,
        function(err)
            showMessage("Nao consegui salvar a ficha agora. Verifique se o proxy local esta aberto e tente novamente.")
        end
    )
end

function aplicarFichaNoTokenSelecionado(nodo)
    if nodo == nil then
        showMessage("Nenhuma ficha selecionada.")
        return
    end

    local token = findSelectedToken()
    if token == nil then
        showMessage("Nenhum token selecionado em uma cena aberta.")
        return
    end

    local nome = cleanText(nodo.nome or "")
    local tamanho = cleanText(nodo.tamanho or "")
    local deslocamento = cleanText(nodo.deslocamento or "")
    local pv = tostring(tonumber(nodo.pv) or 0)
    local mana = tostring(tonumber(nodo.mana) or 0)
    local ca = tostring(tonumber(nodo.ca) or 0)
    local nomeToken = nome

    if tamanho ~= "" then
        nomeToken = nomeToken .. " (" .. tamanho .. ")"
    end

    if deslocamento ~= "" then
        nomeToken = nomeToken .. " - " .. deslocamento
    end

    token:beginUpdate()
    token.name = nomeToken ~= "" and nomeToken or token.name

    token.barColor1 = "#FF0000"
    token.barValue1 = pv
    token.barMax1 = pv

    token.barColor2 = "#0000FF"
    token.barValue2 = mana
    token.barMax2 = mana

    token.barColor3 = "#00FF00"
    token.barValue3 = ca
    token.barMax3 = ""

    local imagemURL = imageURLForDisplay(nodo.imagemURL or "")
    if imagemURL ~= "" and token.image ~= nil then
        pcall(function()
            token.image.url = imagemURL
        end)
    end
    token:endUpdate()

    local ataques = buildTokenAttackPayload(nodo)
    local menuCategories = buildTokenMenuCategories(nodo, ataques)

    prepareTokenUserDataFields(token, {
        "deslocamento",
        TOKEN_NAME_FIELD,
        TOKEN_AVATAR_FIELD,
        TOKEN_ATTACKS_FIELD,
        TOKEN_ATTACK_COUNT_FIELD
    })

    local userData = ensureTokenUserData(token)
    if type(userData) == "table" then
        userData.deslocamento = deslocamento
        userData[TOKEN_NAME_FIELD] = nome
        userData[TOKEN_AVATAR_FIELD] = cleanText(nodo.imagemURL or "")
        writeTokenAttacksToUserData(token, userData, ataques)
        writeTokenMenuCategoriesToUserData(token, userData, menuCategories)

        if #ataques == 0 then
            showMessage("Ficha aplicada ao token, mas nenhum ataque foi encontrado para enviar.")
            return
        end
    end

    if showTokenAttackPopup ~= nil then
        setTimeout(function()
            if token ~= nil and token.isObjectAlive and token.selected then
                showTokenAttackPopup(token.scene, token)
            end
        end, 1)
    end

    showMessage("Ficha aplicada ao token selecionado. Ataques enviados para o token.")
end

local function extractCriaturaXML(xml)
    if not xml then return "" end

    local criatura = xml:match("<criatura[^>]*>%s*(.-)%s*</criatura>")
    if criatura then
        return criatura
    end

    return xml
end

local function extractBlock(xml, tag)
    if not xml then return nil end
    return xml:match("<" .. tag .. "[^>]*>%s*(.-)%s*</" .. tag .. ">")
end

local function splitPlainList(text)
    local res = {}
    local base = cleanText(text)

    if base == "" then
        return res
    end

    base = base:gsub("%s*[|;]%s*", "\n")
    base = base:gsub("%s*,%s*", "\n")

    for item in base:gmatch("([^\n]+)") do
        item = cleanText(item)
        if item ~= "" then
            res[#res + 1] = item
        end
    end

    if #res == 0 and base ~= "" then
        res[1] = base
    end

    return res
end

local function flattenXMLText(xml)
    if not xml then return "" end
    local text = xml:gsub("<[^>]+>", " ")
    return cleanText(text)
end

local function extractList(xml, tag)
    local res = {}
    local block = extractBlock(xml, tag)
    if not block then return res end

    for itemText in block:gmatch("<item>%s*(.-)%s*</item>") do
        local namedItem = extractTag(itemText, "nome")
        if namedItem == "" then namedItem = extractTag(itemText, "name") end
        if namedItem ~= "" then
            res[#res + 1] = namedItem
        else
            res[#res + 1] = cleanText(flattenXMLText(itemText))
        end
    end

    if #res == 0 then
        res = splitPlainList(flattenXMLText(block))
    end

    return res
end

local function extractNumberTag(xml, tag)
    local txt = signedNumberText(extractTag(xml, tag))
    local num = txt:match("([+-]?%d+)")
    return tonumber(num) or 0
end

local function inferAttackQuantidade(nome, descricao, observacoes)
    local base = cleanText(table.concat({
        nome or "",
        descricao or "",
        observacoes or ""
    }, " "))

    if base == "" then
        return ""
    end

    local qtd = base:match("(%d+)%s+ataques?")
    if qtd then
        return qtd
    end

    qtd = base:match("(%d+)%s+golpes?")
    if qtd then
        return qtd
    end

    qtd = cleanText(nome or ""):match("^(%d+)%s+")
    if qtd then
        return qtd
    end

    return ""
end

local function pickTopEntries(list, maxCount, formatter)
    local res = {}

    for i, item in ipairs(list or {}) do
        if i > maxCount then
            break
        end

        local text = formatter(item)
        if cleanText(text) ~= "" then
            res[#res + 1] = text
        end
    end

    return res
end

local function buildHowToPlayText(data)
    if type(data) ~= "table" then
        return ""
    end

    local linhas = {}
    local nome = cleanText(data.nome or "Criatura")

    linhas[#linhas + 1] = "Como jogar com " .. nome

    local perfil = {}
    if cleanText(data.tipo or "") ~= "" then perfil[#perfil + 1] = data.tipo end
    if cleanText(data.tamanho or "") ~= "" then perfil[#perfil + 1] = data.tamanho end
    if data.nd ~= nil and data.nd ~= 0 then perfil[#perfil + 1] = "ND " .. tostring(data.nd) end
    if #perfil > 0 then
        linhas[#linhas + 1] = ""
        linhas[#linhas + 1] = "Perfil: " .. table.concat(perfil, ", ")
    end

    local resumoCombate = {}
    if tonumber(data.pv or 0) > 0 then resumoCombate[#resumoCombate + 1] = "PV " .. tostring(data.pv) end
    if tonumber(data.ca or 0) > 0 then resumoCombate[#resumoCombate + 1] = "Defesa " .. tostring(data.ca) end
    if cleanText(data.deslocamento or "") ~= "" then resumoCombate[#resumoCombate + 1] = "Deslocamento " .. data.deslocamento end
    if #resumoCombate > 0 then
        linhas[#linhas + 1] = "Combate: " .. table.concat(resumoCombate, ", ")
    end

    local resists = {}
    if tonumber(data.fort or 0) ~= 0 then resists[#resists + 1] = "Fort " .. tostring(data.fort) end
    if tonumber(data.ref or 0) ~= 0 then resists[#resists + 1] = "Ref " .. tostring(data.ref) end
    if tonumber(data.von or 0) ~= 0 then resists[#resists + 1] = "Von " .. tostring(data.von) end
    if #resists > 0 then
        linhas[#linhas + 1] = "Resistencias: " .. table.concat(resists, ", ")
    end

    local ataques = pickTopEntries(data.ataques, 3, function(atk)
        local partes = {}
        if cleanText(atk.nome or "") ~= "" then partes[#partes + 1] = atk.nome end
        if cleanText(atk.quantidade or "") ~= "" then partes[#partes + 1] = atk.quantidade .. " ataque(s)" end
        if cleanText(atk.bonus or "") ~= "" then partes[#partes + 1] = "bonus " .. atk.bonus end
        if cleanText(atk.dano or "") ~= "" then partes[#partes + 1] = "dano " .. atk.dano end
        return table.concat(partes, ", ")
    end)

    if #ataques > 0 then
        linhas[#linhas + 1] = ""
        linhas[#linhas + 1] = "Prioridade ofensiva:"
        for _, atk in ipairs(ataques) do
            linhas[#linhas + 1] = "- " .. atk
        end
    end

    local habilidades = pickTopEntries(data.habilidades, 5, function(hab)
        local partes = {}
        if cleanText(hab.nome or "") ~= "" then partes[#partes + 1] = hab.nome end
        if cleanText(hab.custo or "") ~= "" then partes[#partes + 1] = "custo " .. hab.custo end
        if cleanText(hab.descricao or "") ~= "" then partes[#partes + 1] = hab.descricao end
        return table.concat(partes, " - ")
    end)

    if #habilidades > 0 then
        linhas[#linhas + 1] = ""
        linhas[#linhas + 1] = "Recursos e truques:"
        for _, hab in ipairs(habilidades) do
            linhas[#linhas + 1] = "- " .. hab
        end
    end

    local pericias = pickTopEntries(data.pericias, 4, function(p)
        return p
    end)

    if #pericias > 0 then
        linhas[#linhas + 1] = ""
        linhas[#linhas + 1] = "Fora do dano direto:"
        linhas[#linhas + 1] = "- Use as melhores pericias: " .. table.concat(pericias, ", ")
    end

    if cleanText(data.sentidos and table.concat(data.sentidos, ", ") or "") ~= "" then
        linhas[#linhas + 1] = "- Explore os sentidos especiais: " .. table.concat(data.sentidos, ", ")
    end

    if cleanText(data.resistencias and table.concat(data.resistencias, ", ") or "") ~= "" then
        linhas[#linhas + 1] = "- Leve em conta resistencias/imunidades: " .. table.concat(data.resistencias, ", ")
    end

    return table.concat(linhas, "\n")
end

------------------------------------------------------------
-- PARSE XML DA CRIATURA
------------------------------------------------------------

local function parseCriaturaXML(xml, savedOriginal, savedSource)
    xml = extractCriaturaXML(repairImportedText(xml or ""))

    local data = {}

    data.nome         = extractTag(xml, "nome")
    data.nd           = challengeRating(extractTag(xml, "nd")) or 0
    data.tipo         = extractTag(xml, "tipo")
    data.tamanho      = extractTag(xml, "tamanho")
    data.descricao    = extractRawTag(xml, "descricao")

    data.mana         = extractNumberTag(xml, "mana")

    data.pv           = extractNumberTag(xml, "pv")
    data.ca           = extractNumberTag(xml, "ca")
    if data.ca == 0 then
        data.ca = extractNumberTag(xml, "defesa")
    end
    data.deslocamento = cleanMovement(extractTag(xml, "deslocamento"))
    data.iniciativa   = extractNumberTag(xml, "iniciativa")
    data.percepcao    = extractNumberTag(xml, "percepcao")
    data.tesouro      = extractTag(xml, "tesouro")
    data.imagemURL    = extractTag(xml, "imagemURL")
    if data.imagemURL == "" then data.imagemURL = extractTag(xml, "imagem") end
    data.originalSheet = extractRawTag(xml, "originalSheet")
    data.dadosAdicionais = extractRawTag(xml, "dadosAdicionais")
    data.saoNodeSourceJson = extractRawTag(xml, "saoNodeSourceJson")
    local original = trimMultiline(savedOriginal or "")
    local source = trimMultiline(savedSource or "")
    local reference = sheetReference(
        original ~= "" and repairImportedText(original) or data.originalSheet,
        data.dadosAdicionais,
        source ~= "" and repairImportedText(source) or data.saoNodeSourceJson
    )
    data.reference = reference
    for _, key in ipairs({"nd", "ca", "pv", "mana", "iniciativa", "percepcao"}) do
        data[key] = reference[key] or data[key]
    end
    if reference.deslocamento ~= "" then data.deslocamento = reference.deslocamento end

    local atr = extractBlock(xml, "atributos") or ""
    data.atributos = {
        ["for"] = extractNumberTag(atr, "for"),
        ["des"] = extractNumberTag(atr, "des"),
        ["con"] = extractNumberTag(atr, "con"),
        ["int"] = extractNumberTag(atr, "int"),
        ["sab"] = extractNumberTag(atr, "sab"),
        ["car"] = extractNumberTag(atr, "car")
    }
    for _, key in ipairs(ATTRIBUTE_KEYS) do
        data.atributos[key] = reference.attributes[key] or data.atributos[key]
    end

    data.sentidos     = extractList(xml, "sentidos")
    if cleanText(reference.sentidos or "") ~= "" then
        local senses = {}
        for _, item in ipairs(data.sentidos) do
            if normalize(item) ~= "sentidos" and normalize(item) ~= normalize(reference.sentidos) then
                senses[#senses + 1] = item
            end
        end
        senses[#senses + 1] = reference.sentidos
        data.sentidos = senses
    end
    data.pericias     = extractList(xml, "pericias")
    data.resistencias = extractList(xml, "resistencias")
    data.imunidades   = extractList(xml, "imunidades")

    --------------------------------------------------------
    -- DEFESAS: primeiro <defesas>, depois fallback em resistÃªncias
    --------------------------------------------------------
    local defBlock = extractBlock(xml, "defesas") or ""
    data.fort = reference.fort or extractNumberTag(defBlock, "fort")
    data.ref  = reference.ref or extractNumberTag(defBlock, "ref")
    data.von  = reference.von or extractNumberTag(defBlock, "von")
    data.defesas = {
        fort = data.fort,
        ref = data.ref,
        von = data.von
    }

    for _, r in ipairs(data.resistencias) do
        local rlow = r:lower()
        local v = tonumber(r:match("([+-]?%d+)")) or 0

        if reference.fort == nil and data.fort == 0 and rlow:find("fort") then data.fort = v end
        if reference.ref == nil and data.ref == 0 and rlow:find("ref") then data.ref = v end
        if reference.von == nil and data.von == 0 and (rlow:find("von") or rlow:find("vont")) then
            data.von = v
        end
    end

    data.defesas.fort = data.fort
    data.defesas.ref = data.ref
    data.defesas.von = data.von

    --------------------------------------------------------
    -- Equipamentos (sempre array)
    --------------------------------------------------------
    data.equipamentos = extractList(xml, "equipamentos")

    if #data.equipamentos == 0 then
        local eqTexto = extractTag(xml, "equipamentos")
        if eqTexto ~= "" then
            for item in eqTexto:gmatch("([^;,]+)") do
                data.equipamentos[#data.equipamentos + 1] = cleanText(item)
            end
        end
    end

    if #data.equipamentos == 0 then
        data.equipamentos[1] = "nenhum"
    end

    --------------------------------------------------------
    -- Ataques
    --------------------------------------------------------
    data.ataques = {}
    local atkBlock = extractBlock(xml, "ataques")
    if atkBlock then
        for item in atkBlock:gmatch("<item>(.-)</item>") do
            local atk = {
                nome        = extractTag(item, "nome"),
                quantidade  = extractTag(item, "quantidade"),
                bonus       = extractTag(item, "bonus"),
                dano        = extractTag(item, "dano"),
                tipo        = extractTag(item, "tipo"),
                alcance     = extractTag(item, "alcance"),
                critico     = extractTag(item, "critico"),
                descricao   = extractRawTag(item, "descricao"),
                observacoes = extractRawTag(item, "observacoes")
            }

            if atk.quantidade == "" then
                atk.quantidade = inferAttackQuantidade(atk.nome, atk.descricao, atk.observacoes)
            end

            prepareAttackRollFields(atk)

            atk.texto = cleanText(table.concat({
                atk.nome,
                atk.quantidade ~= "" and ("x" .. atk.quantidade) or "",
                atk.bonus ~= "" and atk.bonus or "",
                atk.dano,
                atk.tipo,
                atk.alcance,
                atk.critico,
                atk.descricao,
                atk.observacoes
            }, " "))

            data.ataques[#data.ataques + 1] = atk
        end

        if #data.ataques == 0 then
            for _, itemText in ipairs(splitPlainList(flattenXMLText(atkBlock))) do
                data.ataques[#data.ataques + 1] = {
                    nome = itemText,
                    quantidade = inferAttackQuantidade(itemText, "", ""),
                    bonus = "",
                    dano = "",
                    tipo = "",
                    alcance = "",
                    critico = "",
                    descricao = "",
                    observacoes = "",
                    rolagemAtaque = "",
                    rolagensDano = "",
                    texto = itemText
                }
                prepareAttackRollFields(data.ataques[#data.ataques])
            end
        end
    end

    --------------------------------------------------------
    -- Habilidades
    --------------------------------------------------------
    data.habilidades = {}
    local habBlock = extractBlock(xml, "habilidades")
    if habBlock then
        for item in habBlock:gmatch("<item>(.-)</item>") do
            local hab = {
                nome        = extractTag(item, "nome"),
                descricao   = extractRawTag(item, "descricao"),
                tipo        = extractTag(item, "tipo"),
                custo       = extractTag(item, "custo"),
                recarga     = extractTag(item, "recarga"),
                gatilho     = extractTag(item, "gatilho"),
                rolagem     = extractTag(item, "rolagem"),
                observacoes = extractRawTag(item, "observacoes")
            }
            if hab.tipo == "" then hab.tipo = extractTag(item, "action") end

            hab.texto = cleanText(table.concat({
                hab.nome,
                hab.tipo,
                hab.custo,
                hab.recarga,
                hab.gatilho,
                hab.descricao,
                hab.observacoes
            }, " "))

            data.habilidades[#data.habilidades + 1] = hab
        end

        if #data.habilidades == 0 then
            for _, itemText in ipairs(splitPlainList(flattenXMLText(habBlock))) do
                data.habilidades[#data.habilidades + 1] = {
                    nome = itemText,
                    descricao = "",
                    tipo = "",
                    custo = "",
                    recarga = "",
                    gatilho = "",
                    observacoes = "",
                    texto = itemText
                }
            end
        end
    end

    -- Magias não possuem uma área dedicada na ficha atual; preservamos cada
    -- campo integralmente no texto adicional e em dataIA para futuras views.
    data.magias = {}
    local magBlock = extractBlock(xml, "magias")
    if magBlock then
        for item in magBlock:gmatch("<item>(.-)</item>") do
            local magia = {
                nome = extractTag(item, "nome"), descricao = extractRawTag(item, "descricao"),
                custo = extractTag(item, "custo"), alcance = extractTag(item, "alcance"),
                alvo = extractTag(item, "alvo"), duracao = extractTag(item, "duracao"),
                rolagem = extractTag(item, "rolagem"),
                observacoes = extractRawTag(item, "observacoes")
            }
            magia.texto = cleanText(table.concat({magia.nome, magia.descricao, magia.custo,
                magia.alcance, magia.alvo, magia.duracao, magia.observacoes}, " "))
            data.magias[#data.magias + 1] = magia
        end
    end

    return data
end

------------------------------------------------------------
-- dataIA no node (a partir de xmlCriatura)
------------------------------------------------------------

function rebuildDataIAFromXML(node)
    if node == nil then return nil end
    if node.xmlCriatura == nil or node.xmlCriatura == "" then
        return nil
    end

    local data = parseCriaturaXML(node.xmlCriatura, node.originalSheet or node.textoBrutoIA, node.saoNodeSourceJson)
    if node[TOKEN_STATS_FORMAT_FIELD] ~= "2" then
        local xml = extractCriaturaXML(node.xmlCriatura)
        local attributes = extractBlock(xml, "atributos") or ""
        local defenses = extractBlock(xml, "defesas") or ""

        local function recoverField(field, oldValue, newValue)
            if tostring(node[field]) == tostring(oldValue) and oldValue ~= newValue then
                node[field] = newValue
            end
        end

        recoverField("nd", extractNumberTag(xml, "nd"), data.nd)
        recoverField("deslocamento", extractTag(xml, "deslocamento"), data.deslocamento)
        for _, key in ipairs(ATTRIBUTE_KEYS) do
            local oldValue = tonumber(extractTag(attributes, key):match("(-?%d+)")) or 0
            recoverField("att_" .. key, oldValue, data.atributos[key])
        end
        for _, key in ipairs({"fort", "ref", "von"}) do
            local oldValue = tonumber(extractTag(defenses, key):match("(-?%d+)")) or 0
            recoverField("res_" .. key, oldValue, data[key])
        end
        node[TOKEN_STATS_FORMAT_FIELD] = "2"
    end
    node.dataIA = data
    node.comoJogar = buildHowToPlayText(data)
    node[TOKEN_ATTACKS_FIELD] = encodeTokenAttacks(data.ataques or {})
    return data
end

------------------------------------------------------------
-- BOTÃ•ES DINÃ‚MICOS
------------------------------------------------------------

-- helper central: limpa e recria os botÃµes para o node atual
function rebuildButtonsFromNode(ficha, nodo)
    if not ficha then return end

    local data

    if nodo ~= nil then
        -- SEMPRE tenta reconstruir do XML salvo
        data = rebuildDataIAFromXML(nodo) or nodo.dataIA

        if type(data) ~= "table" then
            data = {pericias = {}, ataques = {}, habilidades = {}}
        end

        nodo.dataIA = data
    else
        data = {pericias = {}, ataques = {}, habilidades = {}}
    end

    rebuildDynamicButtons(ficha, nodo, data)
end

local function addActionRollColumns(parent, title, items, color, data, nodo, prefix, extraColumns)
    local maxItemsPerColumn = 6

    if #items == 0 then
        items = {}
    end

    extraColumns = extraColumns or {}

    if #items == 0 and #extraColumns == 0 then
        return
    end

    local row = GUI.newFlowLayout()
    row.align = "none"
    row.width = 900
    row.autoHeight = true
    row.maxControlsPerLine = 3
    row.minWidth = 270
    row.margins = {bottom = 8}
    row.parent = parent

    local columnCount = math.ceil(#items / maxItemsPerColumn)

    for columnIndex = 1, columnCount do
        local itemCount = math.min(maxItemsPerColumn, #items - ((columnIndex - 1) * maxItemsPerColumn))
        local column = GUI.newLayout()
        column.align = "none"
        column.vertAlign = "leading"
        column.width = 270
        column.height = 32 + (itemCount * 76)
        column.margins = {right = 8, bottom = 8}
        column.parent = row

        local header = GUI.newLabel()
        header.align = "top"
        header.height = 24
        header.text = title .. (columnCount > 1 and (" " .. tostring(columnIndex)) or "")
        header.fontColor = color
        header.fontStyle = "bold"
        header.parent = column

        local startIndex = ((columnIndex - 1) * maxItemsPerColumn) + 1
        local endIndex = math.min(startIndex + maxItemsPerColumn - 1, #items)

        for i = startIndex, endIndex do
            addRectangle(column, prefix .. items[i], data, nodo, {
                align = "top",
                fontColor = color,
                width = 260
            })
        end
    end

    for _, extra in ipairs(extraColumns) do
        local extraItems = extra.items or {}
        if #extraItems > 0 then
            local itemCount = #extraItems
            local column = GUI.newLayout()
            column.align = "none"
            column.vertAlign = "leading"
            column.width = 270
            column.height = 32 + (itemCount * 76)
            column.margins = {right = 8, bottom = 8}
            column.parent = row

            local header = GUI.newLabel()
            header.align = "top"
            header.height = 24
            header.text = extra.title or title
            header.fontColor = extra.color or color
            header.fontStyle = "bold"
            header.parent = column

            for _, item in ipairs(extraItems) do
                addRectangle(column, (extra.prefix or prefix) .. item, data, nodo, {
                    align = "top",
                    fontColor = extra.color or color,
                    width = 260
                })
            end
        end
    end
end

local function buildUntrainedAttributeSkills(data, nodo)
    data = data or {}
    local rating = tostring(data.nd or (nodo and nodo.nd) or 0)
    local numerator, denominator = rating:match("^(%d+)/(%d+)$")
    local nd = tonumber(rating) or (numerator and tonumber(denominator) > 0 and numerator / denominator) or 0
    local base = math.floor(nd / 2) + 2
    local attrs = {
        {"Pericia de Forca", (data.atributos and data.atributos["for"]) or (nodo and nodo.att_for)},
        {"Pericia de Destreza", (data.atributos and data.atributos["des"]) or (nodo and nodo.att_des)},
        {"Pericia de Constituicao", (data.atributos and data.atributos["con"]) or (nodo and nodo.att_con)},
        {"Pericia de Inteligencia", (data.atributos and data.atributos["int"]) or (nodo and nodo.att_int)},
        {"Pericia de Sabedoria", (data.atributos and data.atributos["sab"]) or (nodo and nodo.att_sab)},
        {"Pericia de Carisma", (data.atributos and data.atributos["car"]) or (nodo and nodo.att_car)}
    }
    local skills = {}

    for _, attr in ipairs(attrs) do
        local valor = tonumber(attr[2]) or 0
        local total = valor + base
        local sinal = total >= 0 and "+" or ""
        skills[#skills + 1] = attr[1] .. " " .. sinal .. tostring(total)
    end

    return skills
end

local function addSheetAttackList(parent, data, nodo)
    local attacks = groupTokenAttacks(data.ataques)
    if #attacks == 0 then return end

    local header = GUI.newLabel()
    header.text = "Ataques"
    header.width = 210
    header.height = 22
    header.fontStyle = "bold"
    header.parent = parent

    for _, attack in ipairs(attacks) do
        local row = GUI.newFlowLayout()
        row.width = 620
        row.autoHeight = true
        row.horzAlign = "leading"
        row.parent = parent

        local name = GUI.newLabel()
        name.text = attackDisplayName(attack)
        name.width = 155
        name.height = 28
        name.wordWrap = true
        name.textTrimming = "none"
        name.parent = row

        for _, action in ipairs(attackActions(attack)) do
            local width = math.max(74, math.min(320, #action.text * 7 + 14))
            addRectangle(row, action.text, data, nodo, {
                width = width, height = 26, attack = attack, action = action.kind
            })
        end
        row:needRealign()
    end
end

function rebuildDynamicButtons(ficha, nodo, data)
    local flw = GUI.findControlByName("flwDin", ficha)
    if not flw then return end

    flw.maxControlsPerLine = 1

    for _, c in ipairs(flw:getChildren()) do
        c:destroy()
    end

    local pericias = {}
    for _, p in ipairs(data.pericias or {}) do
        pericias[#pericias + 1] = p
    end

    local periciasAtributo = buildUntrainedAttributeSkills(data, nodo)

    local habilidades = {}
    for _, hab in ipairs(data.habilidades or {}) do
        habilidades[#habilidades + 1] = hab.nome or ""
    end

    addActionRollColumns(flw, "Pericias", pericias, "#56CCF2", data, nodo, "Pericia: ", {
        {title = "Pericias de atributo", items = periciasAtributo, prefix = "Pericia: ", color = "#93C5FD"}
    })
    addSheetAttackList(flw, data, nodo)
    addActionRollColumns(flw, "Habilidades", habilidades, "#BB6BD9", data, nodo, "Hab: ")

    flw:needRepaint()
end

------------------------------------------------------------
-- PREENCHER FICHA
------------------------------------------------------------

local function preencherFicha(ficha, nodo, data)
    if not nodo or not data then return end

    nodo.nome         = data.nome or ""
    nodo.nd           = data.nd or 0
    nodo.tipo         = data.tipo or ""
    nodo.tamanho      = data.tamanho or ""
    nodo.descricao    = data.descricao or ""
    nodo.deslocamento = data.deslocamento or ""
    nodo.iniciativa   = data.iniciativa or 0
    nodo.percepcao    = data.percepcao or 0
    nodo.tesouro      = data.tesouro or ""

    nodo.mana = data.mana or 0

    nodo.pv  = data.pv or 0
    nodo.ca  = data.ca or 0

    nodo.att_for = data.atributos["for"] or 0
    nodo.att_des = data.atributos["des"] or 0
    nodo.att_con = data.atributos["con"] or 0
    nodo.att_int = data.atributos["int"] or 0
    nodo.att_sab = data.atributos["sab"] or 0
    nodo.att_car = data.atributos["car"] or 0

    nodo.res_fort = data.fort or 0
    nodo.res_ref  = data.ref  or 0
    nodo.res_von  = data.von  or 0

    nodo.equipamentos = table.concat(data.equipamentos or {}, ", ")
    nodo.sentidos = table.concat(data.sentidos or {}, ", ")
    nodo.pericias_texto = table.concat(data.pericias or {}, ", ")
    nodo.resistencias_texto = table.concat(data.resistencias or {}, ", ")
    nodo.imunidades_texto = table.concat(data.imunidades or {}, ", ")
    nodo.magias_texto = table.concat((function()
        local lista = {}
        for _, magia in ipairs(data.magias or {}) do lista[#lista + 1] = magia.texto or magia.nome or "" end
        return lista
    end)(), " | ")
    nodo.ataques_texto = table.concat((function()
        local lista = {}
        for _, atk in ipairs(data.ataques or {}) do
            lista[#lista + 1] = atk.texto or atk.nome or ""
        end
        return lista
    end)(), " | ")
    nodo.habilidades_texto = table.concat((function()
        local lista = {}
        for _, hab in ipairs(data.habilidades or {}) do
            lista[#lista + 1] = hab.texto or hab.nome or ""
        end
        return lista
    end)(), " | ")
    -- Campos sem equivalente no template continuam acessíveis e exportáveis.
    nodo.originalSheet = data.originalSheet or ""
    nodo[TOKEN_STATS_FORMAT_FIELD] = "2"
    nodo.dadosAdicionais = data.dadosAdicionais or ""
    nodo.saoNodeSourceJson = data.saoNodeSourceJson or ""
    if data.imagemURL and data.imagemURL ~= "" then nodo.imagemURL = imageURLForSource(data.imagemURL) end
    nodo[TOKEN_ATTACKS_FIELD] = encodeTokenAttacks(data.ataques or {})
    nodo.comoJogar = buildHowToPlayText(data)

    nodo.dataIA = data

    -- A ficha deve ser recebida mesmo se a reconstruÃ§Ã£o visual dos botÃµes
    -- dinÃ¢micos nÃ£o estiver disponÃ­vel nesta versÃ£o do Firecast.
    pcall(rebuildButtonsFromNode, ficha, nodo)
    atualizarImagemDaFicha(ficha, nodo)
    agendarAtualizacaoImagemDaFicha(ficha, nodo)
end

------------------------------------------------------------
-- APLICAR XML NA FICHA (compartilhado entre Gemini e SAO-NODE)
------------------------------------------------------------

local function aplicarXMLNaFicha(ficha, nodo, xml)
    local erro = extractErroXML(xml)
    if erro ~= "" then
        return false, erro
    end

    nodo.xmlCriatura = xml
    local data = parseCriaturaXML(xml)

    if not data or (data.nome or "") == "" then
        return false, nil
    end

    preencherFicha(ficha, nodo, data)
    return true
end

local function nodeHasMeaningfulData(node)
    if type(node) ~= "table" then return false end
    return cleanText(node.nome or "") ~= ""
        or tonumber(node.pv or 0) ~= 0
        or tonumber(node.ca or 0) ~= 0
        or cleanText(node.descricao or "") ~= ""
        or cleanText(node.xmlCriatura or "") ~= ""
        or cleanText(node.originalSheet or "") ~= ""
        or cleanText(node.dadosAdicionais or "") ~= ""
        or cleanText(node.imagemURL or "") ~= ""
end

-- Preserve the existing IA workflow: only that manual action may ask before
-- replacing a ficha already selected by the user. The SAO-NODE bridge creates
-- a new node and calls aplicarXMLNaFicha directly.
aplicarXMLNaFichaComConfirmacao = function(ficha, nodo, xml, onDone)
    local function finish()
        if ficha and ficha.rclMonstros and ficha.rclMonstros.selectedNode ~= nodo then
            if onDone then onDone(false, "a ficha selecionada mudou durante a confirmação") end
            return
        end
        local ok, erro = aplicarXMLNaFicha(ficha, nodo, xml)
        if onDone then onDone(ok, erro) end
    end
    if nodeHasMeaningfulData(nodo) then
        dialogs.confirmYesNo("A ficha selecionada já está preenchida. Substituir os dados atuais?", function(confirmed)
            if confirmed then finish() elseif onDone then onDone(false, "substituição cancelada") end
        end)
    else
        finish()
    end
end

------------------------------------------------------------
-- CHAMAR IA
------------------------------------------------------------

local function chamarOpenAI(ficha, nodo, texto)
    if not nodo then
        showMessage("Nao encontrei a ficha selecionada para preencher.")
        return
    end

    if not texto or texto == "" then
        showMessage("Cole o texto da criatura no campo 'Texto para IA'.")
        return
    end

    local body = json.encode({ prompt = texto })

    httpPOST(
        GEMINI_PROXY_URL,
        body,
        function(xml)
            aplicarXMLNaFichaComConfirmacao(ficha, nodo, xml, function(ok, erro)
                if ok and cleanText(nodo.originalSheet or "") == "" then
                    nodo.originalSheet = texto
                elseif not ok then
                    if erro then
                        showMessage(mensagemAmigavelGemini(erro, 200, xml))
                    else
                        showMessage("A IA respondeu, mas nao consegui montar uma ficha valida. Tente novamente ou ajuste o texto da criatura.")
                    end
                end
            end)
        end,
        function(err, status, responseText)
            showMessage(mensagemAmigavelGemini(err, status, responseText))
        end
    )
end

------------------------------------------------------------
-- FunÃ§Ã£o pÃºblica usada pelo formulÃ¡rio
------------------------------------------------------------

function askAndCallIA(ficha, nodo)
    local txt = nodo and nodo.textoBrutoIA or ""
    chamarOpenAI(ficha, nodo, txt)
end

------------------------------------------------------------
-- BUSCAR MONSTRO JA CADASTRADO NO SAO-NODE
------------------------------------------------------------

local function buscarDoSaoNode(ficha, nodo, campaignId, monsterId)
    if not nodo then
        showMessage("Nao encontrei a ficha selecionada para preencher.")
        return
    end
    if not campaignId or campaignId == "" or not monsterId or monsterId == "" then
        showMessage("Informe a campanha e o ID do monstro no SAO-NODE antes de buscar a ficha.")
        return
    end

    local url = SAO_NODE_PROXY_URL
        .. "?campaignId=" .. urlEncode(campaignId)
        .. "&monsterId=" .. urlEncode(monsterId)
    httpGET(
        url,
        function(xml)
            aplicarXMLNaFichaComConfirmacao(ficha, nodo, xml, function(ok, erro)
                if not ok then
                    if erro then
                        showMessage(mensagemAmigavelSaoNode(erro, 200, xml))
                    else
                        showMessage("O SAO-NODE respondeu, mas nao consegui montar uma ficha valida para esse monstro.")
                    end
                end
            end)
        end,
        function(err, status, responseText)
            showMessage(mensagemAmigavelSaoNode(err, status, responseText))
        end
    )
end

function askSaoNodeAndFill(ficha, nodo)
    local campaignId = nodo and nodo.saoNodeCampaignId or ""
    local monsterId = nodo and nodo.saoNodeMonsterId or ""
    buscarDoSaoNode(ficha, nodo, campaignId, monsterId)
end

-- PONTE SAO-NODE -> FIRECAST
-- Esta é uma fila local sem autenticação: um único consumidor global atende
-- todas as janelas do formulário e confirma somente depois de criar a ficha.

local function bridgeNewConsumerId()
    math.randomseed(os.time())
    return string.format("firecast-%d-%d-%d", os.time(), math.random(100000, 999999), math.random(100000, 999999))
end

local function bridgeStatusText(code, detail)
    local labels = {
        paused = "Pausado",
        connecting = "Conectando",
        waiting = "Aguardando fichas",
        applying = "Aplicando",
        confirming = "Confirmando",
        received = "Recebido",
        offline = "Proxy offline",
        error = "Erro"
    }
    local label = labels[code] or "Estado"
    detail = tostring(detail or "")
    if detail == "" or detail == label then return label end
    return label .. ": " .. detail
end

local function bridgeRenderStatus(form)
    if form == nil then return end
    pcall(function()
        if form.lblSaoNodeStatus ~= nil then
            form.lblSaoNodeStatus.text = bridgeStatusText(saoNodeBridge.statusCode, saoNodeBridge.statusDetail)
        end
        if form.btnAguardarFichas ~= nil then
            form.btnAguardarFichas.text = saoNodeBridge.enabled and saoNodeBridge.targetForm == form
                and "Pausar recebimento" or "Aguardar fichas"
        end
    end)
end

local function bridgeSetStatus(code, detail)
    saoNodeBridge.statusCode = code or "paused"
    saoNodeBridge.statusDetail = tostring(detail or "")
    saoNodeBridge.lastStatus = bridgeStatusText(saoNodeBridge.statusCode, saoNodeBridge.statusDetail)
    for _, form in ipairs(saoNodeBridge.forms) do bridgeRenderStatus(form) end
    if saoNodeBridge.targetForm ~= nil then bridgeRenderStatus(saoNodeBridge.targetForm) end
end

function atualizarStatusRecepcaoSaoNode(form)
    bridgeRenderStatus(form or saoNodeBridge.targetForm)
end

local function bridgeReport(message, code)
    message = tostring(message or "")
    if message ~= "" then bridgeSetStatus(code or "error", message) end
end

local function bridgeConnection(connected)
    saoNodeBridge.connection = connected
    if connected then
        if saoNodeBridge.enabled and (saoNodeBridge.statusCode == "connecting" or saoNodeBridge.statusCode == "offline") then
            bridgeSetStatus("waiting", "Aguardando fichas" .. (saoNodeBridge.lastTransferDetail ~= "" and "; última: " .. saoNodeBridge.lastTransferDetail or ""))
        end
    elseif saoNodeBridge.enabled then
        bridgeSetStatus("offline", "Inicie o proxy em 127.0.0.1:7000")
    end
end

local function bridgeFormAlive(form)
    if form == nil then return false end
    local ok, alive = pcall(function()
        if form.rclMonstros == nil or (form.handle ~= nil and form.handle == 0) then return false end
        return true
    end)
    return ok and alive == true
end

local function bridgePruneForms()
    for i = #saoNodeBridge.forms, 1, -1 do
        if not bridgeFormAlive(saoNodeBridge.forms[i]) then
            table.remove(saoNodeBridge.forms, i)
        end
    end
end

local function bridgeRegisterForm(form)
    bridgePruneForms()
    for _, current in ipairs(saoNodeBridge.forms) do
        if current == form then
            bridgeRenderStatus(form)
            return
        end
    end
    if bridgeFormAlive(form) then
        saoNodeBridge.forms[#saoNodeBridge.forms + 1] = form
        bridgeRenderStatus(form)
    end
end

local function bridgeCurrentForm()
    bridgePruneForms()
    if saoNodeBridge.targetForm ~= nil and bridgeFormAlive(saoNodeBridge.targetForm) then
        return saoNodeBridge.targetForm
    end
    return nil
end

local function bridgeAck(transferId, status, message, onConfirmed)
    if not transferId or transferId == "" or not saoNodeBridge.consumerId then return end
    if saoNodeBridge.ackRequests[transferId] ~= nil then return end
    local cycle = saoNodeBridge.generation
    local receiptToRetry = {status = status, message = message or "", onConfirmed = onConfirmed}
    saoNodeBridge.pendingAcks[transferId] = receiptToRetry
    local body = json.encode({
        consumerId = saoNodeBridge.consumerId,
        status = status,
        message = message or ""
    })
    local request = httpPOST(
        SAO_NODE_BRIDGE_URL .. "/sao-node/transfers/" .. urlEncode(transferId) .. "/ack",
        body,
        function(responseBody)
            if not saoNodeBridge.enabled or cycle ~= saoNodeBridge.generation then return end
            saoNodeBridge.ackRequests[transferId] = nil
            local decoded, receipt = pcall(function() return json.decode(responseBody or "") end)
            if not decoded or type(receipt) ~= "table" or receipt.ok ~= true or receipt.status ~= status then
                bridgeReport("Confirmacao: resposta invalida do proxy; " .. tostring(responseBody or ""), "error")
                return
            end
            saoNodeBridge.pendingAcks[transferId] = nil
            if onConfirmed then onConfirmed() end
        end,
        function(err, statusCode, responseText)
            if not saoNodeBridge.enabled or cycle ~= saoNodeBridge.generation then return end
            saoNodeBridge.ackRequests[transferId] = nil
            bridgeReport("Confirmacao: " .. tostring(err or "erro") .. " (HTTP " .. tostring(statusCode or 0) .. "); " .. tostring(responseText or ""), "error")
        end
    )
    saoNodeBridge.ackRequests[transferId] = request
end

local function bridgeCanWrite(ficha)
    local mesa = nil
    pcall(function() mesa = Firecast.getMesaDe(ficha) end)
    if mesa == nil or mesa.me == nil then return true end
    if mesa.me.isMestre ~= nil then return mesa.me.isMestre == true end
    if mesa.me.isMaster ~= nil then return mesa.me.isMaster == true end
    return true
end

local function bridgeFindExistingNode(ficha, transferId)
    local found = nil
    pcall(function()
        local sheet = ficha and ficha.sheet
        local lista = sheet and sheet.lista
        for _, candidate in ipairs(ndb.getChildNodes(lista) or {}) do
            if tostring(candidate.saoNodeTransferId or "") == transferId then
                found = candidate
                break
            end
        end
    end)
    return found
end

local function bridgeSelectNode(ficha, node)
    pcall(function() ficha.rclMonstros.selectedNode = node end)
    pcall(function()
        if ficha.box ~= nil then
            ficha.box.node = node
            ficha.box.visible = node ~= nil
        end
    end)
end

local function bridgeSavedGroups(sheet)
    local groups = {}
    for _, node in ipairs(ndb.getChildNodes(sheet and sheet.saoNodeGroups)) do
        local ok, saved = pcall(json.decode, node.payload or "")
        if ok and type(saved) == "table" and type(saved.group) == "table" then
            groups[#groups + 1] = {node = node, saved = saved}
        end
    end
    return groups
end

function abrirGruposSaoNode(ficha)
    local groups = bridgeSavedGroups(ficha.sheet)
    if #groups == 0 then
        showMessage("Nenhum grupo recebido do SAO-NODE.")
        return
    end
    table.sort(groups, function(a, b) return a.saved.group.name < b.saved.group.name end)

    local popup = GUI.newPopupForm()
    popup.width, popup.height = 460, 420
    popup.theme, popup.cancelable, popup.drawContainer = "dark", true, true
    local content = GUI.newLayout()
    content.align = "client"
    content.padding = {left = 10, right = 10, top = 10, bottom = 10}
    content.parent = popup

    local picker = GUI.newComboBox()
    picker.align, picker.height, picker.parent = "top", 32, content
    local names, values = {}, {}
    for i, entry in ipairs(groups) do
        names[i], values[i] = entry.saved.group.name, tostring(i)
    end
    picker.items, picker.values = names, values

    local cover = GUI.newImage()
    cover.align, cover.height, cover.style = "top", 155, "autoFit"
    cover.center, cover.parent = true, content

    local rows = GUI.newScrollBox()
    rows.align, rows.parent = "client", content
    local roster
    local function showGroup()
        local entry = groups[tonumber(picker.value) or 1]
        local group = entry.saved.group
        cover.src = imageURLForDisplay(group.imageUrl)
        cover.visible = cover.src ~= ""
        if roster ~= nil then roster:destroy() end
        roster = GUI.newLayout()
        roster.align, roster.parent = "top", rows
        roster.height = math.max(1, #group.members) * 36
        for _, member in ipairs(group.members) do
            local row = GUI.newLayout()
            row.align, row.height, row.parent = "top", 36, roster
            local portrait = GUI.newImage()
            portrait.align, portrait.width, portrait.style = "left", 32, "autoFit"
            portrait.center, portrait.src, portrait.parent = true, imageURLForDisplay(member.imageUrl), row
            local name = GUI.newLabel()
            name.align, name.text, name.parent = "client", member.name, row
            name.margins = {left = 8}
        end
        if #group.members == 0 then
            local empty = GUI.newLabel()
            empty.align, empty.text, empty.parent = "client", "Nenhum jogador no grupo.", roster
        end
    end
    picker.value = "1"
    picker:addEventListener("onChange", showGroup)
    showGroup()
    GUI.showPopup(popup, {onClose = function() popup:destroy() end})
end

local function applyBridgeGroup(ficha, transfer)
    local group = transfer.group
    if type(group) ~= "table" or type(group.id) ~= "string" or type(group.name) ~= "string" or type(group.members) ~= "table" or type(transfer.campaignId) ~= "string" then
        error("Grupo inválido na transferência.")
    end
    local sheet = ficha.sheet
    local node
    for _, entry in ipairs(bridgeSavedGroups(sheet)) do
        if entry.saved.campaignId == transfer.campaignId and entry.saved.group.id == group.id then
            if (tonumber(entry.saved.createdAt) or 0) > (tonumber(transfer.createdAt) or 0) then return end
            node = entry.node
            break
        end
    end
    local payload = json.encode({campaignId = transfer.campaignId, createdAt = transfer.createdAt, group = group})
    if node == nil then
        local groups = sheet.saoNodeGroups or ndb.createChildNode(sheet, "saoNodeGroups")
        node = ndb.createChildNode(groups)
    end
    node.payload = payload
end

local function applyBridgeTransfer(transfer)
    local transferId = tostring(transfer.transferId or transfer.id or "")
    local isGroup = transfer.kind == "group"
    local xml = transfer.xml or transfer.xmlCriatura or ""
    if transferId == "" or (not isGroup and xml == "") then
        bridgeAck(transferId, "failed", "transferencia sem XML ou identificador")
        bridgeReport("Transferencia invalida: faltam XML ou identificador.")
        return
    end
    if saoNodeBridge.seen[transferId] then
        local receipt = saoNodeBridge.pendingAcks[transferId]
        bridgeAck(
            transferId,
            receipt and receipt.status or "applied",
            receipt and receipt.message or (isGroup and "Grupo recebido no MonsterIA" or "Ficha aplicada no MonsterIA"),
            receipt and receipt.onConfirmed
        )
        return
    end

    local ficha = bridgeCurrentForm()
    if ficha == nil then
        bridgeReport("A ficha de destino foi descarregada; a transferencia voltara para a fila.")
        return
    end
    if not bridgeCanWrite(ficha) then
        bridgeAck(transferId, "failed", "Somente o mestre pode receber transferências.")
        bridgeReport("Somente o mestre pode receber transferências.")
        saoNodeBridge.seen[transferId] = true
        return
    end

    local nomeTransferencia = tostring((isGroup and transfer.group and transfer.group.name) or transfer.monsterName or "Criatura")
    saoNodeBridge.lastTransferDetail = nomeTransferencia
    bridgeSetStatus("applying", nomeTransferencia)
    if isGroup then
        applyBridgeGroup(ficha, transfer)
        saoNodeBridge.seen[transferId] = true
        bridgeSetStatus("confirming", nomeTransferencia)
        bridgeAck(transferId, "applied", "Grupo recebido no MonsterIA", function()
            bridgeSetStatus("received", nomeTransferencia .. "; consulte Grupos recebidos")
        end)
        return
    end
    local existing = bridgeFindExistingNode(ficha, transferId)
    if existing ~= nil then
        bridgeSelectNode(ficha, existing)
        saoNodeBridge.seen[transferId] = true
        bridgeSetStatus("confirming", nomeTransferencia)
        bridgeAck(transferId, "applied", "Ficha ja aplicada no MonsterIA", function()
            bridgeSetStatus("received", nomeTransferencia .. "; aguardando novas fichas")
        end)
        return
    end

    local node = nil
    local created = pcall(function() node = ficha.rclMonstros:append() end)
    if not created or node == nil then
        bridgeAck(transferId, "failed", "nao foi possivel criar o registro de monstro")
        bridgeReport("Nao foi possivel criar o registro de monstro.")
        return
    end

    bridgeSelectNode(ficha, node)
    local ok, erro = aplicarXMLNaFicha(ficha, node, xml)
    if ok then
        local source = type(transfer.monster) == "table" and transfer.monster or {}
        local media = type(source.media) == "table" and source.media or {}
        local imageUrl = (type(transfer.imageUrl) == "string" and cleanText(transfer.imageUrl) ~= "" and transfer.imageUrl)
            or transfer.imageURL or transfer.imagemURL or transfer.image
            or source.imageUrl or source.imageURL or source.imagemURL or source.image
            or media.imageUrl or media.imageURL or media.url or media.image
        local originalSheet = type(transfer.originalSheet) == "string" and transfer.originalSheet or source.originalSheet
        local sourceJson = type(transfer.saoNodeSourceJson) == "string" and transfer.saoNodeSourceJson or source.saoNodeSourceJson
        if type(imageUrl) == "string" and cleanText(imageUrl) ~= "" then node.imagemURL = imageURLForSource(imageUrl) end
        if type(originalSheet) == "string" and cleanText(originalSheet) ~= "" then node.originalSheet = originalSheet end
        if type(sourceJson) == "string" and cleanText(sourceJson) ~= "" then node.saoNodeSourceJson = sourceJson end
        node.saoNodeTransferId = transferId
        saoNodeBridge.seen[transferId] = true
        bridgeSetStatus("confirming", nomeTransferencia)
        bridgeAck(transferId, "applied", "Ficha aplicada no MonsterIA", function()
            bridgeSetStatus("received", nomeTransferencia .. "; aguardando novas fichas")
        end)
    else
        pcall(function() ndb.deleteNode(node) end)
        bridgeAck(transferId, "failed", tostring(erro or "XML invalido"))
        bridgeReport("Erro ao aplicar a ficha: " .. tostring(erro or "XML invalido"))
    end
end

local function bridgeAbortRequests()
    if saoNodeBridge.activeRequest ~= nil then
        pcall(function() saoNodeBridge.activeRequest:abort() end)
        saoNodeBridge.activeRequest = nil
    end
    for transferId, request in pairs(saoNodeBridge.ackRequests) do
        pcall(function() request:abort() end)
        saoNodeBridge.ackRequests[transferId] = nil
    end
end

local function bridgeStop(code, detail, clearTarget)
    saoNodeBridge.enabled = false
    saoNodeBridge.generation = saoNodeBridge.generation + 1
    bridgeAbortRequests()
    saoNodeBridge.inFlight = false
    if saoNodeBridge.timer ~= nil then
        clearInterval(saoNodeBridge.timer)
        saoNodeBridge.timer = nil
    end
    if clearTarget then saoNodeBridge.targetForm = nil end
    bridgeSetStatus(code or "paused", detail or "")
end

local function pollSaoNodeBridge()
    bridgePruneForms()
    if not saoNodeBridge.enabled then return end
    local ficha = bridgeCurrentForm()
    if ficha == nil then
        bridgeStop("paused", "Ficha de destino descarregada", true)
        return
    end
    if saoNodeBridge.inFlight then return end
    if not saoNodeBridge.consumerId then saoNodeBridge.consumerId = bridgeNewConsumerId() end
    for transferId, receipt in pairs(saoNodeBridge.pendingAcks) do
        bridgeAck(transferId, receipt.status, receipt.message, receipt.onConfirmed)
    end
    local cycle = saoNodeBridge.generation
    saoNodeBridge.inFlight = true
    if saoNodeBridge.connection ~= true then bridgeSetStatus("connecting", "Conectando ao proxy") end
    local heartbeatBody = json.encode({consumerId = saoNodeBridge.consumerId, ready = true})
    saoNodeBridge.activeRequest = httpPOST(
        SAO_NODE_BRIDGE_URL .. "/sao-node/consumer/heartbeat",
        heartbeatBody,
        function(body)
            if not saoNodeBridge.enabled or cycle ~= saoNodeBridge.generation then return end
            local validHeartbeat, receipt = pcall(function() return json.decode(body or "") end)
            if not validHeartbeat or type(receipt) ~= "table" or receipt.ok ~= true then
                saoNodeBridge.activeRequest = nil
                saoNodeBridge.inFlight = false
                bridgeReport("Heartbeat: resposta invalida do proxy; " .. tostring(body or ""))
                return
            end
            bridgeConnection(true)
            local url = SAO_NODE_BRIDGE_URL .. "/sao-node/transfers/next?consumerId=" .. urlEncode(saoNodeBridge.consumerId) .. "&includeGroups=1"
            saoNodeBridge.activeRequest = httpGET(url,
                function(responseBody, status)
                    if not saoNodeBridge.enabled or cycle ~= saoNodeBridge.generation then return end
                    saoNodeBridge.activeRequest = nil
                    saoNodeBridge.inFlight = false
                    if tonumber(status or 0) == 204 then
                        local detail = "Nenhuma ficha na fila"
                        if saoNodeBridge.lastTransferDetail ~= "" then detail = detail .. "; última: " .. saoNodeBridge.lastTransferDetail end
                        bridgeSetStatus("waiting", detail)
                        return
                    end
                    local ok, payload = pcall(function() return json.decode(responseBody or "") end)
                    if ok and type(payload) == "table" then
                        local transfer = payload.transfer or payload
                        if type(transfer) == "table" and (transfer.transferId or transfer.id) then
                            local applied, applyError = pcall(applyBridgeTransfer, transfer)
                            if not applied then
                                local transferKey = tostring(transfer.transferId or transfer.id or "")
                                bridgeAck(transferKey, "failed", tostring(applyError or "erro interno ao aplicar a ficha"))
                                bridgeReport("Aplicacao: " .. tostring(applyError or "erro interno ao receber a ficha"))
                            end
                        end
                    else
                        bridgeReport("Consulta: JSON invalido do proxy; " .. tostring(payload or responseBody or ""))
                    end
                end,
                function(err, status, responseText)
                    if not saoNodeBridge.enabled or cycle ~= saoNodeBridge.generation then return end
                    saoNodeBridge.activeRequest = nil
                    saoNodeBridge.inFlight = false
                    if tonumber(status or 0) == 0 then
                        bridgeConnection(false)
                        bridgeSetStatus("offline", "Consulta: " .. tostring(err or "proxy indisponivel") .. "; " .. tostring(responseText or ""))
                    else
                        bridgeReport("Consulta: " .. tostring(err or "erro") .. " (HTTP " .. tostring(status) .. "); " .. tostring(responseText or ""))
                    end
                end)
        end,
        function(err, status, responseText)
            if not saoNodeBridge.enabled or cycle ~= saoNodeBridge.generation then return end
            saoNodeBridge.activeRequest = nil
            saoNodeBridge.inFlight = false
            if tonumber(status or 0) == 0 then
                bridgeConnection(false)
                bridgeSetStatus("offline", "Heartbeat: " .. tostring(err or "proxy indisponivel") .. "; " .. tostring(responseText or ""))
            else
                bridgeReport("Heartbeat: " .. tostring(err or "erro") .. " (HTTP " .. tostring(status) .. "); " .. tostring(responseText or ""))
            end
        end
    )
end

function iniciarRecepcaoSaoNode(ficha)
    bridgeRegisterForm(ficha)
    if not saoNodeBridge.enabled then bridgeSetStatus("paused", "Clique em Aguardar fichas") end
end

function alternarRecepcaoSaoNode(ficha)
    bridgeRegisterForm(ficha)
    if saoNodeBridge.enabled and saoNodeBridge.targetForm == ficha then
        bridgeStop("paused", "Clique em Aguardar fichas para retomar", false)
        return
    end
    if not bridgeCanWrite(ficha) then
        bridgeReport("Somente o mestre pode receber monstros.")
        return
    end
    saoNodeBridge.targetForm = ficha
    saoNodeBridge.enabled = true
    saoNodeBridge.generation = saoNodeBridge.generation + 1
    -- A troca de aba invalida a requisição anterior. O callback antigo é
    -- ignorado pelo generation e a nova aba pode consultar imediatamente.
    bridgeAbortRequests()
    saoNodeBridge.inFlight = false
    saoNodeBridge.connection = nil
    bridgeSetStatus("connecting", "Iniciando recepcao")
    if saoNodeBridge.timer == nil then
        saoNodeBridge.timer = setInterval(pollSaoNodeBridge, BRIDGE_POLL_INTERVAL_MS)
    end
    pollSaoNodeBridge()
end

function finalizarRecepcaoSaoNode(ficha)
    for i = #saoNodeBridge.forms, 1, -1 do
        if saoNodeBridge.forms[i] == ficha then table.remove(saoNodeBridge.forms, i) end
    end
    if saoNodeBridge.targetForm == ficha then
        bridgeStop("paused", "Ficha de destino descarregada", true)
    else
        bridgeRenderStatus(ficha)
    end
end

function receberDoSaoNode(ficha)
    if not saoNodeBridge.enabled or saoNodeBridge.targetForm ~= ficha then
        alternarRecepcaoSaoNode(ficha)
    else
        pollSaoNodeBridge()
    end
end

------------------------------------------------------------
-- BOTÃ•ES (AÃ‡Ã•ES / ROLAGENS)
------------------------------------------------------------

local activeDetailPopup = nil

local function closeActiveDetailPopup()
    if activeDetailPopup ~= nil then
        activeDetailPopup:close()
        activeDetailPopup = nil
    end
end

local function limparPrefixoBotao(texto)
    return cleanText((texto or ""):gsub("^[^:]+:%s*", ""))
end

local function buildDetailText(texto, data)
    local nomeLimp = limparPrefixoBotao(texto)

    if texto:match("^Per") then
        return "Pericia", nomeLimp
    end

    if texto:match("^Atk:") then
        for _, atk in ipairs(data.ataques or {}) do
            if normalize(atk.nome) == normalize(nomeLimp) then
                local linhas = {}

                if atk.nome ~= "" then linhas[#linhas + 1] = "Nome: " .. atk.nome end
                if atk.quantidade ~= "" then linhas[#linhas + 1] = "Ataques: " .. atk.quantidade end
                if atk.bonus ~= "" then linhas[#linhas + 1] = "Bonus: " .. atk.bonus end
                if atk.dano ~= "" then linhas[#linhas + 1] = "Dano: " .. atk.dano end
                if atk.tipo ~= "" then linhas[#linhas + 1] = "Tipo: " .. atk.tipo end
                if atk.alcance ~= "" then linhas[#linhas + 1] = "Alcance: " .. atk.alcance end
                if atk.critico ~= "" then linhas[#linhas + 1] = "Critico: " .. atk.critico end
                if atk.descricao ~= "" then linhas[#linhas + 1] = "Descricao: " .. atk.descricao end
                if atk.observacoes ~= "" then linhas[#linhas + 1] = "Observacoes: " .. atk.observacoes end

                return "Ataque", table.concat(linhas, "\n")
            end
        end

        return "Ataque", nomeLimp
    end

    if texto:match("^Hab:") then
        for _, hab in ipairs(data.habilidades or {}) do
            if normalize(hab.nome) == normalize(nomeLimp) then
                local linhas = {}

                if hab.nome ~= "" then linhas[#linhas + 1] = "Nome: " .. hab.nome end
                if hab.tipo ~= "" then linhas[#linhas + 1] = "Tipo: " .. hab.tipo end
                if hab.custo ~= "" then linhas[#linhas + 1] = "Custo: " .. hab.custo end
                if hab.recarga ~= "" then linhas[#linhas + 1] = "Recarga: " .. hab.recarga end
                if hab.gatilho ~= "" then linhas[#linhas + 1] = "Gatilho: " .. hab.gatilho end
                if hab.descricao ~= "" then linhas[#linhas + 1] = "Descricao: " .. hab.descricao end
                if hab.observacoes ~= "" then linhas[#linhas + 1] = "Observacoes: " .. hab.observacoes end

                return "Habilidade", table.concat(linhas, "\n")
            end
        end

        return "Habilidade", nomeLimp
    end

    if texto:match("^Mag:") then
        for _, magia in ipairs(data.magias or {}) do
            if normalize(magia.nome) == normalize(nomeLimp) then
                local linhas = {}

                if magia.nome ~= "" then linhas[#linhas + 1] = "Nome: " .. magia.nome end
                if magia.custo ~= "" then linhas[#linhas + 1] = "Custo: " .. magia.custo end
                if magia.alcance ~= "" then linhas[#linhas + 1] = "Alcance: " .. magia.alcance end
                if magia.alvo ~= "" then linhas[#linhas + 1] = "Alvo: " .. magia.alvo end
                if magia.duracao ~= "" then linhas[#linhas + 1] = "Duracao: " .. magia.duracao end
                if magia.descricao ~= "" then linhas[#linhas + 1] = "Descricao: " .. magia.descricao end

                return "Magia", table.concat(linhas, "\n")
            end
        end

        return "Magia", nomeLimp
    end

    return "Detalhes", nomeLimp
end

local function showDetailPopup(control, texto, data)
    local titulo, conteudo = buildDetailText(texto, data)

    if cleanText(conteudo or "") == "" then
        return
    end

    closeActiveDetailPopup()

    local popup = GUI.newPopupForm()
    popup.width = 420
    local lineCount = 1
    for _ in tostring(conteudo):gmatch("\n") do
        lineCount = lineCount + 1
    end
    popup.height = math.min(520, math.max(180, 92 + (lineCount * 18)))
    popup.theme = "dark"
    popup.cancelable = true
    popup.drawContainer = true
    popup.resizable = false
    popup.movable = false

    local layout = GUI.newLayout()
    layout.align = "client"
    layout.padding = {left = 12, right = 12, top = 12, bottom = 12}
    layout.parent = popup

    local lblTitulo = GUI.newLabel()
    lblTitulo.align = "top"
    lblTitulo.height = 24
    lblTitulo.text = titulo
    lblTitulo.fontSize = 16
    lblTitulo.fontStyle = "bold"
    lblTitulo.parent = layout

    local txtConteudo = GUI.newTextEditor()
    txtConteudo.align = "client"
    txtConteudo.readOnly = true
    txtConteudo.text = conteudo
    txtConteudo.parent = layout

    popup.onClose = function()
        if activeDetailPopup == popup then
            activeDetailPopup = nil
        end

        popup:destroy()
    end

    activeDetailPopup = popup
    GUI.showPopup(popup, {placement = "mouse"})
end

local function rollAttackFromData(chat, nodo, atk, contexto, npcInfo, action)
    if chat == nil or type(atk) ~= "table" then
        return false
    end

    atk = prepareAttackRollFields(atk)

    local nome = atk.nome or ""
    if action == nil or action == "attack" then
        local roll = atk.rolagemAtaque ~= "" and atk.rolagemAtaque or buildAttackRoll(atk.bonus)
        exibirAtaqueLocal(chat, nodo, nome, roll, contexto, npcInfo)
        return true
    end

    local critical = action == "critical"
    if critical then nome = nome .. " (crítico)" end
    local rolls = attackDamageRolls(atk, critical)
    for _, roll in ipairs(rolls) do
        exibirDanoLocal(chat, nodo, nome, roll, contexto, npcInfo)
    end
    return true
end

function addRectangle(flw, texto, data, nodo, opts)
    opts = opts or {}

    local rectangle = GUI.newButton()
    rectangle.align = opts.align or "none"
    rectangle.width = opts.width or 260
    local textLength = #tostring(texto or "")
    rectangle.height = opts.height or math.min(72, math.max(30, 30 * math.ceil(math.max(1, textLength) / 32)))
    rectangle.text = texto
    rectangle.fontColor = opts.fontColor or "white"
    rectangle.horzTextAlign = "leading"
    rectangle.vertTextAlign = "center"
    rectangle.wordWrap = true
    rectangle.textTrimming = "none"
    rectangle.canFocus = false
    rectangle.margins = opts.attack and {right = 4} or {top = 4, bottom = 4, right = 4}
    rectangle.parent = flw

    local nomeLimp = limparPrefixoBotao(texto)

    rectangle:addEventListener("onMenu", function(_, _, event)
        showDetailPopup(rectangle, opts.attack and ("Atk: " .. opts.attack.nome) or texto, data)

        if type(event) == "table" then
            event.handled = true
        end
    end)

    rectangle.onClick = function()
        local mesa = Firecast.getMesaDe(rectangle)
        if not mesa or not mesa.activeChat then
            showMessage("Chat nÃ£o encontrado.")
            return
        end

        local chat = mesa.activeChat

        if opts.attack then
            rollAttackFromData(chat, nodo, opts.attack, rectangle, {
                name = data.nome or (nodo and nodo.nome),
                avatar = nodo and nodo.imagemURL
            }, opts.action)
            return
        end

        ----------------------------------------------------
        -- PERÃCIA
        ----------------------------------------------------
        if texto:match("^Pericia:") or texto:match("^PerÃ­cia:") then
            local num = tonumber(nomeLimp:match("([+-]?%d+)$")) or 0
            local nomePericia = cleanText(nomeLimp:gsub("%s*[+-]?%d+%s*$", ""))
            rolarExpressaoComoNpc(chat, nodo, "Perícia: " .. nomePericia, buildAttackRoll(num), rectangle, {
                name = data.nome or (nodo and nodo.nome),
                avatar = nodo and nodo.imagemURL
            })
            return
        end

        ----------------------------------------------------
        -- ATAQUE
        ----------------------------------------------------
        if texto:match("^Atk:") then
            for _, atk in ipairs(data.ataques or {}) do
                if normalize(atk.nome) == normalize(nomeLimp) then
                    rollAttackFromData(chat, nodo, atk, rectangle, {
                        name = data.nome or (nodo and nodo.nome),
                        avatar = nodo and nodo.imagemURL
                    })
                    return
                end
            end

            showMessage("Ataque nÃ£o encontrado.")
            return
        end

        ----------------------------------------------------
        -- HABILIDADE
        ----------------------------------------------------
        if texto:match("^Hab:") then
            for _, hab in ipairs(data.habilidades or {}) do
                if normalize(hab.nome) == normalize(nomeLimp) then
                    chat:enviarMensagem(
                        string.format("[Â§K2]Habilidade: %s[Â§K1][Â§B]\n%s",
                                      hab.nome or "", hab.descricao or ""))
                    return
                end
            end

            chat:enviarMensagem("Habilidade: " .. nomeLimp)
        end
    end

    flw:needRepaint();

    return rectangle
end

------------------------------------------------------------
-- MENU DE ATAQUES NO TOKEN
------------------------------------------------------------

local activeTokenAttackPopup = nil
local activeTokenAttackScene = nil
local activeTokenAttackTokenId = nil

local function closeActiveTokenAttackPopup()
    local popup = activeTokenAttackPopup

    activeTokenAttackPopup = nil
    activeTokenAttackScene = nil
    activeTokenAttackTokenId = nil

    if popup ~= nil then
        local closed = false

        if GUI.closePopup ~= nil then
            local ok, result = pcall(function()
                return GUI.closePopup(popup)
            end)
            closed = ok and result ~= false
        end

        if not closed then
            pcall(function()
                popup:close()
            end)
        end

        pcall(function()
            popup:destroy()
        end)
    end
end

local function resolveMesaChatFromSceneToken(scene, token)
    local mesa = nil

    if token ~= nil then
        mesa = Firecast.getMesaDe(token)
    end

    if mesa == nil and scene ~= nil then
        mesa = Firecast.getMesaDe(scene)
    end

    if mesa ~= nil then
        return mesa.activeChat
    end

    return nil
end

local function readTokenMenuCategories(token)
    local userData = safeTokenUserData(token)

    if userData == nil then
        return {}
    end

    return readTokenMenuCategoriesFromUserData(userData)
end

local function formatTokenMenuItemText(item)
    local nome = cleanText(item.nome or "")
    local texto = cleanText(item.texto or "")

    if texto ~= "" and texto ~= nome and #texto <= 90 then
        return texto
    end

    return nome ~= "" and nome or texto
end

local function sendTokenInfoToChat(chat, token, item, npcInfo)
    local titulo = cleanText(item.nome or "")
    local texto = cleanText(item.texto or item.descricao or item.observacoes or "")

    if titulo == "" then
        titulo = "Informacao"
    end

    if texto ~= "" and texto ~= titulo then
        enviarLinhaComoNpc(chat, nil, titulo .. "\n" .. texto, nil, token, npcInfo)
    else
        enviarLinhaComoNpc(chat, nil, titulo, nil, token, npcInfo)
    end
end

local function executeTokenMenuItem(categoryKey, item, chat, token, npcInfo, action)
    if categoryKey == "ataques" then
        rollAttackFromData(chat, nil, item, token, npcInfo, action)
        return
    end

    local rolagem = cleanText(item.rolagem or "")

    if rolagem ~= "" then
        rolarExpressaoComoNpc(chat, nil, item.nome or "Rolagem", rolagem, token, npcInfo)
        return
    end

    sendTokenInfoToChat(chat, token, item, npcInfo)
end

local function tokenMenuItemValue(item)
    local texto = trimMultiline(item and item.texto or "")
    local valor = texto:match("^[^:\n]+:%s*(.*)$")

    if valor ~= nil and valor ~= "" then
        return valor
    end

    return texto ~= "" and texto or cleanText(item and item.nome or "")
end

local function tokenMenuBonusText(item, label)
    local texto = tokenMenuItemValue(item)
    local valor = texto:match("([+-]?%d+)%s*$")

    if valor == nil then
        return cleanText(item and item.texto or item and item.nome or "")
    end

    local numero = tonumber(valor) or 0
    local sinal = numero >= 0 and "+" or ""
    local prefixo = label and label ~= "" and (label .. " ") or ""
    return prefixo .. sinal .. tostring(numero)
end

local function takeTokenMenuItem(items, used, predicate)
    for index, item in ipairs(items or {}) do
        if not used[item] and predicate(item) then
            used[item] = true
            return item
        end
    end

    return nil
end

local function tokenAttackIsRanged(atk)
    local alcance = normalize(atk.alcance or "")
    local tipo = normalize(atk.tipo or "")
    local nome = normalize(atk.nome or "")
    return alcance:find("dist", 1, true) ~= nil
        or alcance:find("lon", 1, true) ~= nil
        or tipo:find("dist", 1, true) ~= nil
        or tipo:find("lon", 1, true) ~= nil
        or nome:find("arco", 1, true) ~= nil
        or nome:find("besta", 1, true) ~= nil
end

local function buildTokenMenuRows(categories, legacy)
    local rows = {}
    local used = {}
    local profile = categories.perfil or {}

    local function addRow(fragments)
        if #fragments > 0 then rows[#rows + 1] = fragments end
    end

    local function section(title)
        rows[#rows + 1] = {section = title}
    end

    local function textFragment(text, bold)
        return {text = tostring(text or ""):gsub("%c", " "), bold = bold}
    end

    local function itemFragment(categoryKey, item, display, action)
        return {
            text = display or formatTokenMenuItemText(item),
            item = item,
            categoryKey = categoryKey,
            clickable = action ~= nil or cleanText(item.rolagem or "") ~= "",
            action = action
        }
    end

    local function textBlock(text)
        addRow({{text = trimMultiline(text), copyable = true}})
    end

    local function profileValue(label)
        local item = takeTokenMenuItem(profile, used, function(entry)
            return normalize(entry.nome) == label
        end)
        return item and tokenMenuItemValue(item) or ""
    end

    local name = profileValue("nome")
    local nd = profileValue("nd")
    local kind = profileValue("tipo")
    local size = profileValue("tamanho")
    local defense = profileValue("defesa")
    local hp = profileValue("pv")
    local mana = profileValue("mana")
    local movement = cleanMovement(profileValue("deslocamento"))
    local description = profileValue("descrição")
    if description == "" then description = profileValue("descricao") end
    local notes = profileValue("dados adicionais")
    local original = profileValue("texto original")
    local source = profileValue("fonte")
    local reference = sheetReference(original, notes)
    local stats = legacy and reference or {}

    if legacy and nd ~= "" and type(stats.nd) == "string" and nd == stats.nd:match("^%d+") then
        nd = stats.nd
    end
    if source == "" and reference.book and reference.page then
        source = reference.book .. ", p. " .. tostring(reference.page)
    end

    if #profile > 0 or #(categories.resistencias or {}) > 0 or #(categories.sentidos or {}) > 0 then
        section("Perfil")
        local identity = cleanText(kind .. " " .. size)
        if nd ~= "" then identity = "ND " .. nd .. (identity ~= "" and "  ·  " .. identity or "") end
        if identity ~= "" then addRow({textFragment(identity)}) end

        local awareness = {}
        for _, field in ipairs({{"inici", "Iniciativa"}, {"percep", "Percepção"}}) do
            local item = takeTokenMenuItem(profile, used, function(entry)
                return normalize(entry.nome):find(field[1], 1, true) ~= nil
            end)
            if item then
                awareness[#awareness + 1] = itemFragment("perfil", item, tokenMenuBonusText(item, field[2]))
            end
        end
        local senses = {}
        for _, item in ipairs(categories.sentidos or {}) do
            local text = formatTokenMenuItemText(item)
            if normalize(text) ~= "sentidos" then senses[#senses + 1] = text end
            used[item] = true
        end
        if #senses == 0 and cleanText(reference.sentidos or "") ~= "" then senses[1] = reference.sentidos end
        if #senses > 0 then awareness[#awareness + 1] = textFragment(table.concat(senses, ", ")) end
        addRow(awareness)

        local saves = {}
        if defense ~= "" then saves[#saves + 1] = textFragment("Defesa " .. defense, true) end
        for _, key in ipairs({"fort", "ref", "von"}) do
            local save = takeTokenMenuItem(categories.resistencias, used, function(item)
                return item.rolagem ~= "" and normalize(item.nome):find(key, 1, true) == 1
            end)
            local saved = save and tonumber(tokenMenuItemValue(save):match("[+-]?%d+%s*$"))
            if save and (stats[key] == nil or saved ~= 0) then
                saves[#saves + 1] = itemFragment("resistencias", save, tokenMenuBonusText(save, key:gsub("^%l", string.upper)))
            elseif stats[key] ~= nil then
                local label = key:gsub("^%l", string.upper) .. string.format(" %+d", stats[key])
                local item = {nome = SAVE_NAMES[key], rolagem = buildAttackRoll(stats[key])}
                saves[#saves + 1] = itemFragment("resistencias", item, label)
            end
        end
        addRow(saves)

        local resources = {}
        if hp ~= "" then resources[#resources + 1] = "PV " .. hp end
        if mana ~= "" then resources[#resources + 1] = "PM " .. mana end
        if movement ~= "" then resources[#resources + 1] = "Deslocamento " .. movement end
        if #resources > 0 then addRow({textFragment(table.concat(resources, "  ·  "), true)}) end

        local other = {}
        for _, item in ipairs(categories.resistencias or {}) do
            if not used[item] then
                other[#other + 1] = formatTokenMenuItemText(item)
                used[item] = true
            end
        end
        if #other > 0 then addRow({textFragment(table.concat(other, "  ·  "))}) end
    end

    local attacks = groupTokenAttacks(categories.ataques or {})
    if #attacks > 0 then
        section("Ataques")
        local lastGroup
        for _, atk in ipairs(attacks) do
            local group = tokenAttackIsRanged(atk) and "À distância" or "Corpo a corpo"
            if group ~= lastGroup then
                addRow({textFragment(group)})
                lastGroup = group
            end
            local row = {textFragment(attackDisplayName(atk), true)}
            for _, action in ipairs(attackActions(atk)) do
                row[#row + 1] = itemFragment("ataques", atk, action.text, action.kind)
            end
            addRow(row)

            local kindText = cleanText(atk.tipo or "")
            local kindNormalized = normalize(kindText):gsub("À", "a"):gsub("à", "a"):gsub("â", "a")
            if kindNormalized == "corpo a corpo" or kindNormalized == "a distancia" then kindText = "" end
            local details = cleanText(table.concat({kindText, atk.alcance or "", atk.descricao or "", atk.observacoes or ""}, " "))
            if details ~= "" then addRow({textFragment(details)}) end
        end
    end

    local attributes = {}
    for _, item in ipairs(categories.atributos or {}) do
        local key = normalize(item.nome):match("^%a+")
        local value = key and (stats.attributes or {})[key]
        local saved = tonumber(tokenMenuItemValue(item))
        if value and saved and (saved == 0 or saved == -value) then
            local label = key:upper() .. " " .. tostring(value)
            attributes[#attributes + 1] = itemFragment("atributos", {nome = label, rolagem = buildAttackRoll(value)}, label)
        else
            attributes[#attributes + 1] = itemFragment("atributos", item)
        end
        used[item] = true
    end
    if #attributes > 0 then
        section("Atributos")
        addRow(attributes)
    end

    local skills = {}
    for _, item in ipairs(categories.pericias or {}) do
        if normalize(item.nome) ~= "perícias" and normalize(item.nome) ~= "pericias" then
            skills[#skills + 1] = itemFragment("pericias", item)
        end
        used[item] = true
    end
    if #skills > 0 then
        section("Perícias")
        addRow(skills)
    end

    local function abilities(title, spells)
        local entries = {}
        for _, item in ipairs(categories.habilidades or {}) do
            if (item.tipo == "magia") == spells then
                entries[#entries + 1] = item
                used[item] = true
            end
        end
        if #entries == 0 then return end
        section(title)
        for _, item in ipairs(entries) do
            local details = cleanText(item.descricao or "")
            local kindText = not spells and cleanText(item.tipo or "") or ""
            local heading = item.nome .. (kindText ~= "" and ("  ·  " .. kindText) or "")
            local row = {itemFragment("habilidades", item, heading)}
            if details ~= "" and normalize(details) ~= normalize(item.nome) then
                row[#row + 1] = textFragment(details)
            end
            addRow(row)
        end
    end
    abilities("Habilidades", false)
    abilities("Magias", true)

    if #(categories.equipamentos or {}) > 0 then
        section("Equipamento e tesouro")
        for _, item in ipairs(categories.equipamentos) do
            addRow({textFragment(formatTokenMenuItemText(item))})
            used[item] = true
        end
    end

    for _, group in ipairs(TOKEN_MENU_CATEGORIES) do
        if group.key ~= "ataques" then
            for _, item in ipairs(categories[group.key] or {}) do
                if not used[item] then addRow({itemFragment(group.key, item)}) end
            end
        end
    end
    if description ~= "" then
        section("Descrição")
        textBlock(description)
    end
    if notes ~= "" and not reference.saoNodeDump then
        section("Dados adicionais")
        textBlock(notes)
    end

    if original ~= "" or source ~= "" then
        section("Texto original")
        if source ~= "" then
            local page = source:match("^Ameaças de Arton, p%. (%d+)$")
            local url = page == "115"
                and ("https://jamboeditora.com.br/wp-content/uploads/2023/09/t20-ameacas-de-arton-previa-bonus.pdf#page=" .. page)
            addRow({{text = source, url = url, clickable = url ~= nil and url ~= false}})
        end
        if original ~= "" then
            textBlock(original)
        else
            addRow({textFragment("Texto indisponível na importação.")})
        end
    end
    return rows, name ~= "" and name or nil
end

local function estimateTokenTextWidth(text, fontSize)
    local characters = utf8.len(text) or #text
    local _, narrow = text:gsub("[ ilI.,:;]", "")
    local _, wide = text:gsub("[MWmw@]", "")
    return math.max(8, math.ceil((characters * 0.61 - narrow * 0.23 + wide * 0.22) * (fontSize or 13)) + 5)
end

local function tokenWrappedTextHeight(text, width, fontSize)
    local lines = 0
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        lines = lines + math.max(1, math.ceil(estimateTokenTextWidth(line, fontSize) / width))
    end
    return math.ceil(lines * fontSize * 1.3) + 4
end

local function createTokenInlineRectangle(parent, fragment, scene, token, npcInfo, contentWidth)
    local texto = fragment.text
    local damage = fragment.action == "damage" or fragment.action == "critical"
    local rectangle = GUI.newRectangle()
    rectangle.color = damage and "#3B302B" or "#292D35"
    rectangle.strokeColor = damage and "#826449" or "#565D68"
    rectangle.strokeSize = 1
    rectangle.cornerType = "innerRound"
    local textWidth = math.min(contentWidth - 13, estimateTokenTextWidth(texto))
    rectangle.width = textWidth + 10
    rectangle.height = math.max(24, tokenWrappedTextHeight(texto, textWidth, 13))
    rectangle.margins = {right = 3, top = 1, bottom = 1}
    rectangle.cursor = "handPoint"
    rectangle.hitTest = true
    rectangle.parent = parent

    local label = GUI.newLabel()
    label.align = "client"
    label.text = texto
    label.fontSize = 13
    label.fontColor = fragment.url and "#B8D7FF" or (damage and "#FBE0BE" or "#F3F4F6")
    label.horzTextAlign = "center"
    label.vertTextAlign = "center"
    label.margins = {left = 5, right = 5}
    label.wordWrap = true
    label.textTrimming = "none"
    label.hitTest = false
    label.parent = rectangle

    rectangle.onClick = function()
        if fragment.url then
            GUI.openInBrowser(fragment.url)
            return
        end
        local chat = resolveMesaChatFromSceneToken(scene, token)
        if chat == nil then
            showMessage("Chat não encontrado.")
            return
        end
        executeTokenMenuItem(fragment.categoryKey, fragment.item, chat, token, npcInfo, fragment.action)
    end

    return rectangle
end

local function renderTokenMenuRow(parent, fragments, scene, token, npcInfo, contentWidth)
    if fragments.section then
        local bar = GUI.newRectangle()
        bar.align = "top"
        bar.height = 22
        bar.margins = {top = 5, bottom = 2, right = 4}
        bar.color = "#30343B"
        bar.strokeSize = 0
        bar.hitTest = false
        bar.parent = parent

        local label = GUI.newLabel()
        label.align = "client"
        label.margins = {left = 6}
        label.fontSize = 13
        label.fontStyle = "bold"
        label.fontColor = "#E8EBF0"
        label.text = fragments.section
        label.hitTest = false
        label.parent = bar
        return bar.height + 7
    end

    if #fragments == 1 and fragments[1].copyable then
        local fragment = fragments[1]
        local label = GUI.newLabel()
        label.align = "top"
        label.height = tokenWrappedTextHeight(fragment.text, contentWidth, 13)
        label.fontSize = 13
        label.vertTextAlign = "leading"
        label.wordWrap = true
        label.textTrimming = "none"
        label.text = fragment.text
        label.hitTest = true
        label:addEventListener("onMenu", function(_, _, event)
            require("system").setClipboardText(fragment.text)
            if type(event) == "table" then event.handled = true end
        end)
        label.parent = parent
        return label.height
    end

    local row = GUI.newFlowLayout()
    row.align = "top"
    row.width = contentWidth
    row.autoHeight = true
    row.maxControlsPerLine = 80
    row.lineSpacing = 1
    row.horzAlign = "leading"
    row.vertAlign = "center"
    row.parent = parent

    local rowHeight, lineHeight, lineWidth = 0, 0, 0
    for _, fragment in ipairs(fragments) do
        if fragment.text ~= "" then
            local width, height
            if fragment.clickable then
                local button = createTokenInlineRectangle(row, fragment, scene, token, npcInfo, contentWidth)
                width, height = button.width + 3, button.height + 2
            else
                local label = GUI.newLabel()
                label.width = math.min(contentWidth, estimateTokenTextWidth(fragment.text))
                label.height = tokenWrappedTextHeight(fragment.text, label.width, 13)
                label.text = fragment.text
                label.fontSize = 13
                label.wordWrap = true
                label.textTrimming = "none"
                label.vertTextAlign = "center"
                label.fontColor = "#E5E7EB"
                if fragment.bold then
                    label.fontStyle = "bold"
                end
                label.horzTextAlign = "leading"
                label.margins = {right = math.min(3, contentWidth - label.width)}
                label.parent = row
                width, height = math.min(contentWidth, label.width + 3), label.height
            end
            if lineWidth + width > contentWidth then
                rowHeight = rowHeight + lineHeight + 1
                lineWidth, lineHeight = 0, 0
            end
            lineWidth = lineWidth + width
            lineHeight = math.max(lineHeight, height)
        end
    end

    row:needRealign()
    return rowHeight + lineHeight
end

showTokenAttackPopup = function(scene, token)
    if scene == nil or token == nil or not token.isObjectAlive then
        closeActiveTokenAttackPopup()
        return
    end

    local categories, legacy = readTokenMenuCategories(token)
    local ataques = readTokenAttacks(token)

    if next(categories) == nil and #ataques > 0 then
        categories.ataques = ataques
    end

    if next(categories) == nil then
        closeActiveTokenAttackPopup()
        return
    end

    closeActiveTokenAttackPopup()

    local npcInfo = getTokenNpcInfo(token)
    local rows, name = buildTokenMenuRows(categories, legacy)
    name = name or npcInfo.name
    local maxLineWidth = 420
    for _, row in ipairs(rows) do
        local width = 0
        for _, fragment in ipairs(row) do
            if not fragment.copyable then
                width = width + estimateTokenTextWidth(fragment.text) + (fragment.clickable and 13 or 3)
            end
        end
        maxLineWidth = math.max(maxLineWidth, width)
    end

    local contentWidth = math.min(640, math.max(maxLineWidth, estimateTokenTextWidth(name, 22)))
    local titleHeight = tokenWrappedTextHeight(name, contentWidth, 22)
    local popup = GUI.newPopupForm()
    popup.width = contentWidth + 40
    popup.height = 400
    popup.theme = "dark"
    popup.cancelable = true
    popup.drawContainer = true
    popup.resizable = false
    popup.movable = true

    local layout = GUI.newLayout()
    layout.align = "client"
    layout.padding = {left = 8, right = 8, top = 8, bottom = 8}
    layout.parent = popup

    local titulo = GUI.newLabel()
    titulo.align = "top"
    titulo.height = titleHeight
    titulo.text = name
    titulo.fontSize = 22
    titulo.fontStyle = "bold"
    titulo.fontColor = "#FFFFFF"
    titulo.wordWrap = true
    titulo.textTrimming = "none"
    titulo.parent = layout

    local lista = GUI.newScrollBox()
    lista.align = "client"
    lista.parent = layout

    local rowsHeight = 0
    for _, row in ipairs(rows) do
        rowsHeight = rowsHeight + renderTokenMenuRow(lista, row, scene, token, npcInfo, contentWidth)
    end
    popup.height = math.min(650, math.max(200, titleHeight + rowsHeight + 58))
    lista:needRepaint()

    activeTokenAttackPopup = popup
    activeTokenAttackScene = scene
    activeTokenAttackTokenId = token.objectID

    local function onClosed()
        if activeTokenAttackPopup == popup then
            activeTokenAttackPopup = nil
            activeTokenAttackScene = nil
            activeTokenAttackTokenId = nil
        end

        pcall(function()
            popup:destroy()
        end)
    end

    pcall(function()
        GUI.showPopup(popup, {placement = "mouse", onClose = onClosed})
    end)

end

local function tokenFromSelection(scene, item)
    if item ~= nil and item.isObjectAlive and item.isType ~= nil and item:isType("token") then
        return item
    end

    local items = scene and scene.items or nil
    local selection = items and items.selection or nil

    for _, selected in ipairs(selection or {}) do
        if selected ~= nil and selected.isObjectAlive and selected.isType ~= nil and selected:isType("token") then
            return selected
        end
    end

    return nil
end

local function isMouseThreeEvent(...)
    local args = {...}

    for _, value in ipairs(args) do
        if type(value) == "table" then
            local button = value.button or value.mouseButton or value.which
            if button == 2 or button == "middle" or button == "mid" or button == "mouseMiddle" or button == "mbMiddle" then
                return true
            end
        end
    end

    return false
end

local function registerTokenAttackPopupPlugin()
    if MonsterIATokenAttackPluginHandle ~= nil then
        pcall(function()
            SceneLib.unregisterPlugin(MonsterIATokenAttackPluginHandle)
        end)
        MonsterIATokenAttackPluginHandle = nil
    end

    MonsterIATokenAttackPluginHandle = SceneLib.registerPlugin(function(scene)
        local items = scene and scene.items or nil

        if items == nil then
            return
        end

        local viewport = scene and scene.viewport or nil
        if viewport ~= nil and viewport.addEventListener ~= nil then
            viewport:addEventListener("onMouseDown", function(...)
                if not isMouseThreeEvent(...) then
                    return
                end

                local token = tokenFromSelection(scene, nil)
                if token ~= nil and token.isObjectAlive and token.selected then
                    setTimeout(function()
                        if token.isObjectAlive and token.selected then
                            showTokenAttackPopup(scene, token)
                        end
                    end, 1)
                end
            end)
        end

        items:addEventListener("OnItemDeselected", function(item)
            if item == nil then
                closeActiveTokenAttackPopup()
            elseif activeTokenAttackTokenId ~= nil and item.objectID == activeTokenAttackTokenId then
                closeActiveTokenAttackPopup()
            end
        end)
    end)
end

registerTokenAttackPopupPlugin()

