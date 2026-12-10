const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { lua, lauxlib, lualib, to_luastring, to_jsstring } = require("fengari");
const interop = require("fengari-interop");

const source = fs.readFileSync(path.join(__dirname, "..", "scripts", "MonsterIA.lua"), "utf8");

function runLua(chunk, globals = {}) {
  const L = lauxlib.luaL_newstate();
  lualib.luaL_openlibs(L);
  lauxlib.luaL_requiref(L, to_luastring("js"), interop.luaopen_js, 1);
  lua.lua_pop(L, 1);
  for (const [name, value] of Object.entries(globals)) {
    interop.push(L, value);
    lua.lua_setglobal(L, to_luastring(name));
  }
  const status = lauxlib.luaL_loadstring(L, to_luastring(chunk));
  if (status !== lua.LUA_OK) {
    throw new Error(`Lua load error: ${to_jsstring(lua.lua_tostring(L, -1))}`);
  }
  const result = lua.lua_pcall(L, 0, 0, 0);
  if (result !== lua.LUA_OK) {
    throw new Error(`Lua runtime error: ${to_jsstring(lua.lua_tostring(L, -1))}`);
  }
  return {
    call(name, args = []) {
      lua.lua_getglobal(L, to_luastring(name));
      for (const arg of args) interop.push(L, arg);
      const callResult = lua.lua_pcall(L, args.length, 1, 0);
      if (callResult !== lua.LUA_OK) {
        throw new Error(`Lua call error: ${to_jsstring(lua.lua_tostring(L, -1))}`);
      }
      const value = interop.tojs(L, -1);
      lua.lua_pop(L, 1);
      return value;
    }
  };
}

const groupingEnd = source.indexOf("local function splitTokenAttackLine");
const groupingStart = source.indexOf("local function cleanText");
assert.ok(groupingStart >= 0 && groupingEnd > groupingStart);
const groupingChunk = `${source.slice(groupingStart, groupingEnd)}\n__groupTokenAttacks = groupTokenAttacks\n__groupSample = function() return groupTokenAttacks({{nome = "Espada longa", quantidade = "", bonus = "+15", dano = "1d8+15", critico = "19"}, {nome = "Espada longa", quantidade = "", bonus = "+15", dano = "1d8+15", critico = "19"}, {nome = "Mordida", quantidade = "1", bonus = "+12", dano = "1d6+10", critico = "19"}}) end\n__groupCount = function(items) return #items end\n__groupItem = function(items, index) return items[index] end`;

const rowsEnd = source.indexOf("local function tokenFromSelection", groupingStart);
assert.ok(rowsEnd > groupingStart);
const jsonSource = fs.readFileSync(path.join(__dirname, "..", "scripts", "json.lua"), "utf8");
const rowsChunk = `local json = (function()\n${jsonSource}\nend)()\n${source.slice(groupingStart, rowsEnd)}
__categoriesSample = function()
    local categories = buildTokenMenuCategories({
        nome = "Hobgoblin", nd = 2, iniciativa = 0, percepcao = 0,
        pericias_texto = "Iniciativa +4, Oficio (armeiro) +2.",
        sentidos = "Percepção +1, visão no escuro"
    }, {})
    local function has(items, value)
        for _, item in ipairs(items) do
            if item.nome == value then return true end
        end
        return false
    end
    return {
        initiative = has(categories.perfil, "Iniciativa 4"),
        perception = has(categories.perfil, "Percepção 1"),
        skills = #categories.pericias,
        senses = #categories.sentidos
    }
end

__renderSample = function(xml, legacyNotes)
    local controls = {}
    local function control(kind)
        local object = {
            kind = kind, id = #controls + 1, needRealign = function() end, needRepaint = function() end,
            addEventListener = function() end, destroy = function() end
        }
        controls[#controls + 1] = object
        return object
    end
    GUI = {showPopup = function() end, closePopup = function() end}
    for _, kind in ipairs({"PopupForm", "Layout", "ScrollBox", "FlowLayout", "Rectangle", "Label"}) do
        GUI["new" .. kind] = function() return control(kind) end
    end

    local creature = parseCriaturaXML(xml)
    local token = {userData = {}, isObjectAlive = true}
    local node = {dataIA = creature}
    local categories = buildTokenMenuCategories(node, creature.ataques)
    writeTokenMenuCategoriesToUserData(token, token.userData, categories)
    if legacyNotes then
        token.userData[TOKEN_STATS_FORMAT_FIELD] = nil
        for index, item in ipairs(categories.perfil) do
            if item.nome == "Dados adicionais" then
                token.userData[tokenMenuField("perfil", index, "texto")] = "Dados adicionais: " .. legacyNotes
            end
            if item.nome == "ND" then
                token.userData[tokenMenuField("perfil", index, "texto")] = "ND: 1"
            end
        end
    end
    showTokenAttackPopup({}, token)

    local result = {sections = {}}
    for _, object in ipairs(controls) do
        if object.text == "Gnoll capanga" then result.title = object end
        if object.text == "Iniciativa +3" then result.initiative = object end
        if object.text == "Fort +5" then result.fort = object end
        if object.text == "Ref +3" then result.ref = object end
        if object.text == "Von +0" then result.von = object end
        if object.text == "SAB: -1" then result.wisdom = object end
        if object.text == "Faro" or object.text == "faro" then result.sense = object end
        if (object.text or ""):find("ND 1/2", 1, true) == 1 then result.nd = object end
        if (object.text or ""):find("Tamanho:", 1, true) == 1 then result.notes = object end
        if (object.text or ""):find("Original da ficha", 1, true) == 1 then result.original = object end
        if object.text == "Ameaças de Arton, p. 115" then result.source = object end
        if object.text == "Espada curta" then result.sword = object end
        if object.text == "Mordida" then result.bite = object end
        if object.kind == "Label" and object.parent.kind == "Rectangle" then
            if object.parent.parent.kind == "ScrollBox" then
                result.sections[#result.sections + 1] = object.text
            elseif object.text == "Ataque +9" and not result.attack then result.attack = object
            elseif object.text == "Dano 1d6+3" and not result.damage then result.damage = object
            elseif object.text == "Crítico 19+" then result.critical = object end
        end
    end
    result.sections = table.concat(result.sections, ";")

    Firecast = {getMesaDe = function() return {activeChat = {}} end}
    rolarExpressaoComoNpc = function(_, _, _, roll) result.roll = roll end
    result.initiative.parent.onClick()
    local originalAttack = rollAttackFromData
    rollAttackFromData = function(_, _, item, _, _, action) result[action .. "Click"] = item.nome end
    result.attack.parent.onClick()
    result.damage.parent.onClick()
    result.critical.parent.onClick()
    rollAttackFromData = originalAttack
    if result.source then
        GUI.openInBrowser = function(url) result.sourceUrl = url end
        result.source.parent.onClick()
    end
    return result
end

__rollAction = function(xml, action, attackIndex)
    local expressions, messages = {}, {}
    rrpg = {
        interpretarRolagem = function(expression)
            expressions[#expressions + 1] = expression
            local roll = {ops = {}, total = 0}
            for sign, number, dice, faces in expression:gmatch("([+-]?)(%d+)(d?)(%d*)") do
                local value = tonumber(number)
                if dice == "d" then
                    local face = tonumber(faces)
                    local outcomes = {}
                    local outcome = face == 20 and 19 or 3
                    for index = 1, value do outcomes[index] = outcome end
                    roll.ops[#roll.ops + 1] = {tipo = "dado", face = face, resultados = outcomes}
                    value = value * outcome
                end
                roll.total = roll.total + (sign == "-" and -value or value)
            end
            function roll:getPossuiAlgumDado() return #self.ops > 0 end
            function roll:rolarLocalmente() end
            function roll:getResultado() return self.total end
            return roll
        end
    }
    enviarLinhaComoNpc = function(_, _, message)
        messages[#messages + 1] = message:gsub("%[§[^%]]+%]", "")
    end
    local creature = parseCriaturaXML(xml)
    executeTokenMenuItem("ataques", creature.ataques[attackIndex], {}, {}, {}, action)
    return {expressions = table.concat(expressions, ";"), messages = table.concat(messages, "\\n")}
end

__migrateSheet = function(xml)
    local node = {xmlCriatura = xml, nd = 1, res_fort = 0, res_ref = 6, att_sab = 1,
        deslocamento = "Deslocamento Deslocamento 9m (6q)"}
    rebuildDataIAFromXML(node)
    local result = node.res_fort
    node.res_fort = 0
    rebuildDataIAFromXML(node)
    return {nd = node.nd, fort = result, ref = node.res_ref, wisdom = node.att_sab,
        movement = node.deslocamento, editedFort = node.res_fort}
end`;

const gnollXml = `<criatura>
  <nome>Gnoll capanga</nome><tamanho>MÃ©dio</tamanho><iniciativa>3</iniciativa><nd>1/2</nd>
  <atributos><sab>–1</sab></atributos>
  <defesas><fort>0</fort><ref>0</ref><von>0</von></defesas>
  <deslocamento>Deslocamento Deslocamento 9m (6q)</deslocamento>
  <dadosAdicionais>Tamanho: MÃ©dio
Fonte: AmeaÃ§as de Arton</dadosAdicionais>
  <ataques>
    <item><nome>Espada curta</nome><bonus>9</bonus><dano>1d6+3, 19</dano></item>
    <item><nome>Mordida</nome><bonus>9</bonus><dano>1d6+3</dano></item>
  </ataques>
  <habilidades><item><nome>Bote</nome></item></habilidades>
  <magias><item><nome>Exemplo de magia</nome></item></magias>
</criatura>`;

const legacyGnollNotes = "ND: 1/2 Tamanho: MÃ©dio combat: defesa: 14 vontade: 0 reflexos: 3 fortitude: 5 "
  + "deslocamento: 9m (6q) resources: pv: 8 attributes: sab: -1 statsVisibility: ND: discoverable "
  + "Fonte bibliogrÃ¡fica: AmeaÃ§as de Arton, p. 115 Sentidos DescriÃ§Ã£o: faro INFORMAÃ‡Ã•ES ADICIONAIS";

const gnollSource = {
  statBlocks: {
    default: {
      nd: "1/2",
      combat: { fortitude: 5, reflexos: 3, vontade: 0, deslocamento: "9m (6q)" },
      attributes: { sab: "–1" }
    }
  },
  components: [{ kind: "trait", data: { name: "Sentidos", description: "faro" } }],
  extensions: { tormenta20Library: { sources: [{ book: "Ameaças de Arton", page: 115 }] } }
};

const gnollWithSource = gnollXml.replace("</criatura>",
  `<originalSheet>Original da ficha\nTeste com acentos.</originalSheet>
  <saoNodeSourceJson>${JSON.stringify(gnollSource)}</saoNodeSourceJson></criatura>`);

test("agrupa ataques idênticos e mantém ataques diferentes independentes", () => {
  const runtime = runLua(groupingChunk);
  const groupedValue = runtime.call("__groupSample");

  const grouped = {
    length: runtime.call("__groupCount", [groupedValue]),
    get(index) { return runtime.call("__groupItem", [groupedValue, index]); }
  };

  assert.equal(grouped.length, 2);
  assert.equal(grouped.get(1).get("quantidade"), "2");
  assert.equal(grouped.get(2).get("nome"), "Mordida");
});

test("o popup mostra o título e rola a iniciativa ao clicar no retângulo inteiro", () => {
  const runtime = runLua(rowsChunk);
  const view = runtime.call("__renderSample", [gnollXml]);
  assert.equal(view.get("title").get("parent").get("kind"), "Layout");
  assert.equal(view.get("title").get("textTrimming"), "none");
  assert.equal(view.get("initiative").get("parent").get("kind"), "Rectangle");
  assert.equal(view.get("initiative").get("hitTest"), false);
  assert.equal(view.get("roll"), "1d20+3");
  assert.equal(view.get("notes").get("text"), "Tamanho: Médio\nFonte: Ameaças de Arton");
  assert.equal(view.get("notes").get("parent").get("kind"), "ScrollBox");
  const olderView = runtime.call("__renderSample", [gnollXml, "Tamanho: MÃ©dio. AmeaÃ§as de Arton."]);
  assert.equal(olderView.get("notes").get("text"), "Tamanho: Médio. Ameaças de Arton.");
});

test("separa as seções, empilha os ataques e associa cada botão à sua ação", () => {
  const runtime = runLua(rowsChunk);
  const view = runtime.call("__renderSample", [gnollWithSource]);
  assert.equal(view.get("sections"), "Perfil;Ataques;Atributos;Habilidades;Magias;Dados adicionais;Texto original");
  assert.notEqual(view.get("sword").get("parent").get("id"), view.get("bite").get("parent").get("id"));
  assert.equal(view.get("attackClick"), "Espada curta");
  assert.equal(view.get("damageClick"), "Espada curta");
  assert.equal(view.get("criticalClick"), "Espada curta");
  assert.equal(view.get("original").get("text"), "Original da ficha\nTeste com acentos.");
  assert.match(view.get("sourceUrl"), /jamboeditora\.com\.br.*#page=115$/);
});

test("usa o bloco original de estatísticas na importação e recupera tokens antigos", () => {
  const runtime = runLua(rowsChunk);
  for (const example of [[gnollWithSource], [gnollXml, legacyGnollNotes]]) {
    const view = runtime.call("__renderSample", example);
    assert.match(view.get("nd").get("text"), /^ND 1\/2/);
    assert.equal(view.get("fort").get("text"), "Fort +5");
    assert.equal(view.get("ref").get("text"), "Ref +3");
    assert.equal(view.get("von").get("text"), "Von +0");
    assert.equal(view.get("sense").get("text"), "faro");
    assert.match(view.get("sourceUrl"), /#page=115$/);
  }

  const migrated = runtime.call("__migrateSheet", [gnollWithSource]);
  assert.equal(migrated.get("nd"), "1/2");
  assert.equal(migrated.get("fort"), 5);
  assert.equal(migrated.get("ref"), 6);
  assert.equal(migrated.get("wisdom"), -1);
  assert.equal(migrated.get("movement"), "9m (6q)");
  assert.equal(migrated.get("editedFort"), 0);
});

test("recupera iniciativa e percepção dos campos textuais sem duplicá-las nas perícias", () => {
  const runtime = runLua(rowsChunk);
  const info = runtime.call("__categoriesSample");
  assert.equal(info.get("initiative"), true);
  assert.equal(info.get("perception"), true);
  assert.equal(info.get("skills"), 1);
  assert.equal(info.get("senses"), 1);
});

test("o ataque rola o d20 sozinho e o dano normal e crítico são ações independentes", () => {
  const runtime = runLua(rowsChunk);
  const attack = runtime.call("__rollAction", [gnollXml, "attack", 1]);
  assert.equal(attack.get("expressions"), "1d20+9");
  assert.doesNotMatch(attack.get("messages"), /Dano/);
  const normal = runtime.call("__rollAction", [gnollXml, "damage", 1]);
  assert.equal(normal.get("expressions"), "1d6+3");
  assert.match(normal.get("messages"), /Dano: Espada curta - 1d6 \+ 3 = \[ 3 \] = 6/);
  const critical = runtime.call("__rollAction", [gnollXml, "critical", 1]);
  assert.equal(critical.get("expressions"), "2d6+3");
  assert.match(critical.get("messages"), /Dano: Espada curta \(crítico\) - 2d6 \+ 3 = \[ 3, 3 \] = 9/);
  assert.equal(runtime.call("__rollAction", [gnollXml, "damage", 2]).get("expressions"), "1d6+3");
});

test("preserva todos os termos de dano e multiplica apenas os dados da arma", () => {
  const runtime = runLua(rowsChunk);
  const complexXml = gnollXml.replace("1d6+3, 19", "1d6 + 1d4 + 3, 19/x3").replace("<bonus>9", "<bonus>-2");
  assert.equal(runtime.call("__rollAction", [complexXml, "attack", 1]).get("expressions"), "1d20-2");
  assert.equal(runtime.call("__rollAction", [complexXml, "critical", 1]).get("expressions"), "3d6+1d4+3");
});

test("o popup usa linhas compactas e retângulos para os elementos roláveis", () => {
  assert.match(source, /GUI\.newFlowLayout\(\)/);
  assert.match(source, /GUI\.newRectangle\(\)/);
  assert.match(source, /popup\.width = contentWidth \+ 40/);
  assert.doesNotMatch(source, /fontStyle = fragment\.bold and "bold" or "normal"/);
  assert.match(source, /GUI\.showPopup\(popup, \{placement = "mouse", onClose = onClosed\}\)/);
  assert.doesNotMatch(source, /scene\.viewport:showForm\(popup/);
  assert.doesNotMatch(source, /scene\.viewport:closeForm\(popup/);
  assert.match(source, /viewport:addEventListener\("onMouseDown"/);
  assert.match(source, /button == 2/);
  assert.doesNotMatch(source, /button == "right"/);
  assert.doesNotMatch(source, /items:addEventListener\("OnItemSelected"/);
});
