//! End-to-end bundle test: Lua/templates execute before data blobs are published.
const std = @import("std");
const expander = @import("bundle_expander.zig");
const encoder = @import("encoder");

const source =
    "==English==\n===Noun===\n{{forms-alias|mouse}}\n" ++
    "# A small rodent.\n{{Template:Template:nested}}\n{{nested}}\n{{T:nested}}\n" ++
    "{{:SharedAlias}}\n{{WT:Sandbox}}\n" ++
    "{{User:Fixture/Forms|word=mouse}}\n" ++
    "{{#categorytree:Integration categories|mode=pages}}\n" ++
    "# Missing transclusions: {{User:Absent}} / {{:Absent article}} / {{Category:Absent}}\n" ++
    "# Styled kanji: '''<span class=\"Jpan\" lang=\"ja\">兇</span>''' / '''<span lang=\"ja\">[[:凶#Japanese|凶]]</span>'''\n" ++
    "# Title magic: {{SUBJECTSPACE:Wiktionary talk:Sandbox}} / {{TALKSPACE:WT:Sandbox}}\n" ++
    "# Foreign parser aliases: {{#استدعاء:IntegrationExports|ok}} / {{#لو:yes|wrong Arabic if|bad}} / {{نط:10}}\n" ++
    "# Parser functions: {{#time:Y M d|2013-3-31 +8 days}} / {{#formatdate:2010-01-02|dmy}} / {{#sub:αβγ|-1}} / {{#iferror:{{#expr:bogus}}|ERR|OK}}\n" ++
    "# Synth fork: {{#invoke:IntegrationSynth|run|forked}}\n" ++
    "# Pure fork: {{#invoke:IntegrationPureDataProbe|run}}\n" ++
    "# Legacy varargs: {{#invoke:IntegrationLegacyVarargs|run}}\n" ++
    "# Nullable shapes: {{#invoke:IntegrationNullableShape|run}}\n" ++
    "# Iterator mutation: {{#invoke:IntegrationForms|iterator_mutation_probe}}\n" ++
    "# Invoke values: {{#invoke:IntegrationForms|object_result}} / {{#invoke:IntegrationForms|multiple_results}} / {{#iferror:{{#invoke:IntegrationForms|object_result_error}}|conversion caught|BAD}} / {{#iferror:{{#invoke:IntegrationForms|nil_hole_result}}|hole caught|BAD}}\n" ++
    "# Captured fork: {{#invoke:IntegrationCapturedProbe|run}}\n" ++
    "# Repair recovery: {{repair-parent|x=term&lt;t:gloss&gt;}}\n" ++
    "# Graceful Lua error: {{#invoke:IntegrationForms|fail_probe}}\n" ++
    "# Missing export recovery: {{#iferror:{{#invoke:IntegrationExports|absent}}|ERR|BAD}} / {{#iferror:{{#invoke:IntegrationExports|value}}|ERR|BAD}} / {{#iferror:{{#invoke:IntegrationExports|callable}}|ERR|BAD}}\n" ++
    "# Preserved invoke boundary: A{{#invoke:IntegrationExports|absent}}B; next {{#invoke:IntegrationExports|ok}}\n" ++
    "# Formatting magic: {{formatnum:11000}} / {{formatnum:1,234.50|R}} / {{anchorencode:[[foo|A B]] <b>x</b>&nbsp;C}}\n" ++
    "# Title parts: {{#titleparts:A/B/C|1|2}} / {{#titleparts:A/B/C|-1}}\n" ++
    "# Escaped title: {{PAGENAMEE:Appendix:A B/é?x}} / {{FULLPAGENAMEE:Appendix:A B/é?x}}\n" ++
    "# Subpage namespaces: {{BASEPAGENAME:Template:foo/bar}} / {{BASEPAGENAME:Category:foo/bar}}\n" ++
    "# Site magic: {{SERVER}} / {{SERVERNAME}}\n" ++
    "# Revision metadata: {{PAGEID}} / {{REVISIONID}} / {{REVISIONTIMESTAMP}} / {{REVISIONUSER}} / {{PAGEID:rat}} / {{REVISIONUSER:rat}}\n";
const styled_heading_source =
    "==English==\n" ++
    "=== <b><i><span class=label lang=fr dir=rtl style=\"color:red\">Noun</span></i></b> ===\n" ++
    "# Styled heading definition.\n#: Styled heading example.\n";

const nullable_shape_module_source =
    \\local function verify(mode, middle)
    \\local function maybe(mode)
    \\ if mode == 1 then return { value = 'table' } end
    \\ if mode == 2 then return nil end
    \\ return false
    \\end
    \\ local second, third, used = 0, 0, 0
    \\ local function step2() second = second + 1; return middle end
    \\ local function step3() third = third + 1; return { value = 'last' } end
    \\ local function consume(t) used = used + 1; assert(t.value == 'table') end
    \\ local local_value = maybe(mode)
    \\ if local_value and step2() and step3() then assert(local_value.value == 'table'); consume(local_value) end
    \\ local expected_second = mode == 1 and 1 or 0
    \\ local expected_third = mode == 1 and middle and 1 or 0
    \\ assert(second == expected_second and third == expected_third and used == expected_third, 'direct nullable AND effects')
    \\ assert((not local_value) == (mode ~= 1), 'nullable not')
    \\ local fallback_calls = 0
    \\ local function fallback() fallback_calls = fallback_calls + 1; return 'fallback' end
    \\ local selected = local_value or fallback()
    \\ assert(fallback_calls == (mode == 1 and 0 or 1), 'nullable OR effects')
    \\ assert(mode == 1 and selected.value == 'table' or mode ~= 1 and selected == 'fallback', 'nullable OR operand')
    \\ local captured = maybe(mode)
    \\ local function from_upvalue()
    \\  if captured and step2() and step3() then assert(captured.value == 'table'); consume(captured) end
    \\  assert((not captured) == (mode ~= 1), 'upvalue nullable not')
    \\ end
    \\ if captured and step2() and step3() then assert(captured.value == 'table'); consume(captured) end
    \\ from_upvalue()
    \\ assert(second == expected_second * 3 and third == expected_third * 3 and used == expected_third * 3, 'cell and upvalue nullable AND effects')
    \\ local mutable = maybe(mode)
    \\ if middle then mutable = maybe(mode) end
    \\ if mutable and step2() and step3() then assert(mutable.value == 'table'); consume(mutable) end
    \\ assert(second == expected_second * 4 and third == expected_third * 4 and used == expected_third * 4, 'mutable nullable AND effects')
    \\end
    \\for mode = 1, 3 do verify(mode, true); verify(mode, false) end
    \\return {run=function() return 'nullable shape guards verified' end}
;

const loop_capture_module_source =
    \\do
    \\ local outer=0
    \\ local read,set={},{ }
    \\ for i=1,3 do
    \\  read[i]=function() return i,outer end
    \\  set[i]=function(value) i=value;outer=outer+1 end
    \\ end
    \\ for i=1,3 do local value,shared=read[i]();assert(value==i and shared==0,"numeric iteration cell") end
    \\ set[1](11);set[2](22)
    \\ local a,x=read[1]();local b,y=read[2]();local z,w=read[3]()
    \\ assert(a==11 and b==22 and z==3 and x==2 and y==2 and w==2,"numeric sibling updates and shared outer")
    \\end
    \\do
    \\ local outer=0
    \\ local read,set={},{ }
    \\ for key,value in ipairs({10,20,30}) do
    \\  read[key]=function() return key,value,outer end
    \\  set[key]=function(k,v) key=k;value=v;outer=outer+1 end
    \\ end
    \\ for i=1,3 do local key,value,shared=read[i]();assert(key==i and value==i*10 and shared==0,"generic key/value iteration cells") end
    \\ set[1](11,110)
    \\ local a,b,c=read[1]();local d,e,f=read[2]();local g,h,j=read[3]()
    \\ assert(a==11 and b==110 and c==1 and d==2 and e==20 and f==1 and g==3 and h==30 and j==1,"generic sibling updates and shared outer")
    \\end
    \\do
    \\ local read,set={},{ }
    \\ for i=1,3 do
    \\  local body=i*10
    \\  local function get() return body end
    \\  read[i]=get;set[i]=function(value) body=value end
    \\ end
    \\ assert(read[1]()==10 and read[2]()==20 and read[3]()==30,"numeric body locals")
    \\ set[2](25);assert(read[1]()==10 and read[2]()==25 and read[3]()==30,"numeric body sibling cell")
    \\end
    \\do
    \\ local read,set={},{ }
    \\ for key,value in ipairs({10,20,30}) do
    \\  local body=value+key
    \\  read[key]=function() return body end
    \\  set[key]=function(value) body=value end
    \\ end
    \\ assert(read[1]()==11 and read[2]()==22 and read[3]()==33,"generic body locals")
    \\ set[1](15);assert(read[1]()==15 and read[2]()==22 and read[3]()==33,"generic body sibling cell")
    \\end
    \\do
    \\ local read,set={},{ }
    \\ local i=1
    \\ while i<=3 do
    \\  local body=i*10
    \\  read[i]=function() return body end
    \\  set[i]=function(value) body=value end
    \\  i=i+1
    \\ end
    \\ assert(read[1]()==10 and read[2]()==20 and read[3]()==30,"while body locals")
    \\ set[2](25);assert(read[1]()==10 and read[2]()==25 and read[3]()==30,"while body sibling cell")
    \\end
    \\do
    \\ local read,set={},{ }
    \\ local i=0
    \\ repeat
    \\  i=i+1
    \\  local body=i*10
    \\  read[i]=function() return body end
    \\  set[i]=function(value) body=value end
    \\ until i==3
    \\ assert(read[1]()==10 and read[2]()==20 and read[3]()==30,"repeat body locals")
    \\ set[3](35);assert(read[1]()==10 and read[2]()==20 and read[3]()==35,"repeat body sibling cell")
    \\end
    \\do
    \\ local escaped={}
    \\ for i=1,2 do
    \\  for j=1,2 do
    \\   local body=i*10+j
    \\   escaped[(i-1)*2+j]=function() return function() return i,j,body end end
    \\  end
    \\ end
    \\ for index=1,4 do
    \\  local i,j,body=escaped[index]()()
    \\  local expected_i=index<=2 and 1 or 2
    \\  local expected_j=index%2==1 and 1 or 2
    \\  assert(i==expected_i and j==expected_j and body==expected_i*10+expected_j,"nested escaped iteration captures")
    \\ end
    \\end
    \\do
    \\ local sum=0
    \\ for i=1,3 do sum=sum+i end
    \\ for key,value in ipairs({10,20,30}) do sum=sum+value end
    \\ assert(sum==66,"uncaptured loop behavior")
    \\end
;
const module_source = loop_capture_module_source ++ "\n" ++ invocation_shared_root_probe_source ++ "\n" ++
    \\local concat_prefix = 'A'
    \\local concat_first = concat_prefix .. ('\000' .. 'β')
    \\assert(concat_first == 'A\000β')
    \\assert(concat_first .. ('c' .. '') == 'A\000βc')
    \\assert(('\255' .. '\000') == string.char(255, 0))
    \\local function concat_dynamic(x) return x .. ('b' .. 'c') end
    \\assert(concat_dynamic('a') == 'abc')
    \\local concat_mutable = 'old'
    \\local function concat_change() concat_mutable = 'new'; return 'tail' end
    \\assert(concat_mutable .. concat_change() == 'oldtail' and concat_mutable == 'new')
    \\assert(not pcall(function() return ('a' .. 'b') .. {} end))
    \\assert('x' .. 12 == 'x12')
    \\local concat_ok, concat_error = pcall(function()
    \\    return ('a' .. 'b') .. (function() error('concat-late-error') end)()
    \\end)
    \\assert(not concat_ok and tostring(concat_error):find('concat-late-error', 1, true))
    \\local forms = require('Module:IntegrationFormsAlias')
    \\local synth = require('Module:IntegrationSynth')
    \\assert(synth.kind == 'mixed' and synth.answer == 42 and synth.nested.ok == true)
    \\assert(synth.run('direct') == 'synth:direct')
    \\synth.run = function(x) return 'mutated:' .. x end
    \\assert(synth.run('direct') == 'mutated:direct')
    \\assert(require('Module:IntegrationSynth') == synth)
    \\assert(package.loaded['Module:IntegrationSynth'] == synth)
    \\local pure = require('Module:IntegrationPureData')
    \\assert(pure.alpha[2] == 2 and pure.beta.ok == true and pure.beta.extra == 'x')
    \\pure.beta.extra = 'mutated'
    \\assert(require('Module:IntegrationPureData') == pure)
    \\assert(require('Module:IntegrationPureData').beta.extra == 'mutated')
    \\local captured = require('Module:IntegrationCapturedRoot')
    \\assert(captured('direct') == 'captured:direct')
    \\assert(require('Module:IntegrationCapturedRoot') == captured)
    \\assert(package.loaded['Module:IntegrationCapturedRoot'] == captured)
    \\local captured_override = function(x) return 'override:' .. x end
    \\package.loaded['Module:IntegrationCapturedRoot'] = captured_override
    \\assert(require('Module:IntegrationCapturedRoot') == captured_override)
    \\assert(require('Module:IntegrationCapturedRoot')('direct') == 'override:direct')
    \\package.loaded['Module:IntegrationCapturedRoot'] = captured
    \\local saved_next = next
    \\assert(type(saved_next) == 'function')
    \\local poison = require('Module:IntegrationPoison')
    \\assert(poison.probe() == 'poison' and next == 'poison', 'required module writes the shared global')
    \\next = 'local-poison'
    \\local local_pairs_text = ''
    \\for k, v in pairs({x = 1}) do local_pairs_text = local_pairs_text .. k .. v end
    \\assert(local_pairs_text == 'x1' and next == 'local-poison')
    \\assert(poison.probe() == 'local-poison', 'returned function observes late caller rebinding')
    \\next = saved_next
    \\assert(poison.probe() == saved_next, 'restored builtin binding is shared too')
    \\local large_static = require('Module:IntegrationLargeStatic')
    \\assert(large_static.k129[1] == 129 and large_static.k129[2] == 'v129')
    \\local bit32 = require('bit32')
    \\assert(bit32.band(240, 60) == 48 and bit32.bor(16, 3, 64) == 83)
    \\assert(require('bit32') == bit32)
    \\local libraryUtil = require('libraryUtil')
    \\libraryUtil.checkType('integration', 1, 'ok', 'string')
    \\local type_ok, type_err = pcall(libraryUtil.checkType, 'integration', 2, 7, 'string')
    \\assert(not type_ok and type_err == "bad argument #2 to 'integration' (string expected, got number)")
    \\libraryUtil.checkTypeMulti('integration', 1, 7, {'string', 'number'})
    \\local checkNamed = libraryUtil.checkTypeForNamedArg
    \\checkNamed('_formatLink', 'link', 'سِجِلّ', 'string', true)
    \\checkNamed('_formatLink', 'display', nil, 'string', true)
    \\local named_ok, named_err = pcall(checkNamed, 'integration', 'target', 7, 'string')
    \\assert(not named_ok and named_err == "bad named argument target to 'integration' (string expected, got number)")
    \\assert(require('libraryUtil') == libraryUtil)
    \\assert(type(debug) == 'table' and type(debug.traceback) == 'function')
    \\assert(debug.getmetatable == nil and debug.getinfo == nil)
    \\local protected_pairs = setmetatable({x = 1}, {__metatable = 'hidden', __pairs = function() return next, {y = 2}, nil end})
    \\local protected_pairs_text = ''
    \\for k, v in pairs(protected_pairs) do protected_pairs_text = protected_pairs_text .. k .. v end
    \\assert(protected_pairs_text == 'y2' and getmetatable(protected_pairs) == 'hidden')
    \\local protected_ipairs = setmetatable({1}, {__metatable = false, __ipairs = function() return ipairs({7, 8}) end})
    \\local protected_ipairs_text = ''
    \\for i, v in ipairs(protected_ipairs) do protected_ipairs_text = protected_ipairs_text .. i .. v end
    \\assert(protected_ipairs_text == '1728')
    \\local false_pairs_ok = pcall(function() for _ in pairs(setmetatable({}, {__pairs = false})) do end end)
    \\local false_ipairs_ok = pcall(function() for _ in ipairs(setmetatable({}, {__ipairs = false})) do end end)
    \\assert(not false_pairs_ok and not false_ipairs_ok)
    \\local order_mt = {__lt = function(a, b) return a.n < b.n end}
    \\local order_a = setmetatable({n = 1}, order_mt)
    \\local order_b = setmetatable({n = 2}, order_mt)
    \\assert(order_a < order_b and order_a <= order_b and not (order_b <= order_a) and order_b >= order_a)
    \\order_mt.__le = function() return false end
    \\assert(not (order_a <= order_b))
    \\local bad_a = setmetatable({}, {__lt = function() return true end})
    \\local bad_b = setmetatable({}, {__lt = function() return true end})
    \\local bad_compare_ok = pcall(function() return bad_a < bad_b end)
    \\assert(not bad_compare_ok)
    \\assert(tonumber(' \t1\r\n') == 1 and tonumber('0x10') == 16 and tonumber('0x10', 10) == 16)
    \\assert(tonumber('+0xFF', 16) == 255 and tonumber(10, 16) == 16 and tonumber('0xFF', 34) == 38673)
    \\assert(tonumber('-FFFFFFFFFFFFFFFF', 16) == 1 and tonumber('F.F', 16) == nil)
    \\assert(1 + ' 2 ' == 3 and 1 + '0x10' == 17)
    \\local function guarded_arith(a, b) return a + b, a - b, a * b, a / b, a % b, a ^ b end
    \\local ga, gs, gm, gd, gr, gp = guarded_arith(6, 2)
    \\assert(ga == 8 and gs == 4 and gm == 12 and gd == 3 and gr == 0 and gp == 36)
    \\assert(select(1, guarded_arith(' 2 ', 1)) == 3 and select(1, guarded_arith('0x10', 1)) == 17)
    \\local function guarded_compare(a, b) return a == b, a ~= b, a < b, a <= b, a > b, a >= b end
    \\local eq, ne, lt, le, gt, ge = guarded_compare(2, 3)
    \\assert(not eq and ne and lt and le and not gt and not ge)
    \\local nan = 0 / 0
    \\local nan_eq, nan_ne, nan_lt = guarded_compare(nan, nan)
    \\assert(not nan_eq and nan_ne and not nan_lt)
    \\local inf = 1 / 0
    \\assert(select(1, guarded_arith(inf, 1)) == inf)
    \\local _, _, neg_zero = guarded_arith(-0, 1)
    \\assert(neg_zero == 0 and 1 / neg_zero < 0)
    \\local boxed_events = {}
    \\local boxed_mt = {__add = function(a, b) boxed_events[#boxed_events + 1] = 'add'; return 19 end}
    \\local boxed_obj = setmetatable({}, boxed_mt)
    \\local function guarded_add(a, b) return a + b end
    \\assert(guarded_add(boxed_obj, 1) == 19 and boxed_events[1] == 'add')
    \\local boxed_bad = pcall(function() return select(1, guarded_arith(true, 1)) end)
    \\assert(not boxed_bad)
    \\local compare_bad = pcall(function() return select(3, guarded_compare(1, '1')) end)
    \\assert(not compare_bad)
    \\local order = {}
    \\local function mark(n) order[#order + 1] = n; return n end
    \\assert(mark(1) + mark(2) == 3 and order[1] == 1 and order[2] == 2)
    \\assert(tostring(1 / 3) == '0.33333333333333' and tostring(1e14) == '1e+14' and tostring(1e13) == '10000000000000')
    \\assert(tostring(1e-6) == '1e-06' and tostring(-0) == '-0' and (-0) .. '/' .. 1e14 == '-0/1e+14')
    \\assert(string.format('%s', 1 / 3) == '0.33333333333333')
    \\local base_type_ok = pcall(tonumber, true, 16)
    \\assert(not base_type_ok)
    \\local alias_name = 'Module:IntegrationFormsAlias'
    \\assert(require(alias_name).mouse == 'mice')
    \\return {
    \\iterator_mutation_probe = function()
    \\    local other = {outside = true, nested = true}
    \\    local function delete_existing(t, expected, expected_count)
    \\        local seen, count = {}, 0
    \\        for k, v in pairs(t) do
    \\            assert(expected[k] == v and not seen[k])
    \\            seen[k], count = true, count + 1
    \\            -- Both nested calls overwrite iterator hints before current-key deletion.
    \\            assert(next(other) ~= nil)
    \\            local inner_count = 0
    \\            for inner_key, inner_value in pairs(t) do
    \\                assert(expected[inner_key] == inner_value)
    \\                inner_count = inner_count + 1
    \\            end
    \\            assert(inner_count == expected_count - count + 1)
    \\            t[k] = nil
    \\        end
    \\        assert(count == expected_count and next(t) == nil)
    \\        for k in pairs(expected) do assert(seen[k]) end
    \\        assert(not pcall(next, t, 'neverInserted'))
    \\    end
    \\    local fixed = {alpha = 1, beta = 2, gamma = 3, removed = 4}
    \\    fixed.removed = nil
    \\    delete_existing(fixed, {alpha = 1, beta = 2, gamma = 3}, 3)
    \\    assert(fixed.alpha == nil and fixed.beta == nil and fixed.gamma == nil)
    \\    local mapped, expected = {}, {}
    \\    for i = 1, 37 do
    \\        local key = 'map-' .. i
    \\        mapped[key], expected[key] = i, i
    \\    end
    \\    delete_existing(mapped, expected, 37)
    \\    local choices = {left = 1, right = 2}
    \\    for i = 1, 2 do
    \\        local key = i == 1 and 'left' or 'right'
    \\        choices[key] = i + 10
    \\    end
    \\    delete_existing(choices, {left = 11, right = 12}, 2)
    \\    -- Updating existing keys is separate from deletion; no new key is inserted.
    \\    local overwrite, original, visited = {}, {}, {}
    \\    for i = 1, 53 do
    \\        local key = 'live-' .. i
    \\        overwrite[key], original[key] = i, i
    \\    end
    \\    local count = 0
    \\    for key, value in pairs(overwrite) do
    \\        assert(original[key] == value and not visited[key])
    \\        visited[key], count = true, count + 1
    \\        assert(next(other) ~= nil)
    \\        local inner_count = 0
    \\        for inner_key in pairs(overwrite) do
    \\            assert(original[inner_key] ~= nil)
    \\            inner_count = inner_count + 1
    \\        end
    \\        assert(inner_count == 53)
    \\        overwrite[key] = value + 1000
    \\    end
    \\    assert(count == 53)
    \\    for key, value in pairs(original) do
    \\        assert(visited[key] and overwrite[key] == value + 1000)
    \\    end
    \\    assert(not pcall(next, overwrite, 'neverInserted'))
    \\    return 'iterator mutation verified'
    \\end,
    \\object_result = function(frame)
    \\    local ret = mw.html.create('div')
    \\    ret:cssText('column-width: 20ch; vertical-align: top;')
    \\    ret:wikitext('[[Cerdanya|column object text]]')
    \\    ret:allDone()
    \\    return ret
    \\end,
    \\multiple_results = function(frame)
    \\    local object = setmetatable({}, {__tostring = function()
    \\        assert(mw.getCurrentFrame() == frame)
    \\        return 'frame object'
    \\    end})
    \\    return 'many:', false, 12, object, nil
    \\end,
    \\nil_hole_result = function()
    \\    return 'first', nil, 'tail'
    \\end,
    \\object_result_error = function()
    \\    return setmetatable({}, {__tostring = function() error('object conversion failure') end})
    \\end,
    \\frame_probe = function(frame) return frame.args.x end,
    \\repair_parent_probe = function(frame)
    \\    local x = frame:getParent().args.x
    \\    if string.find(x, '&lt;', 1, true) then error('Invalid page title "Reconstruction:Probe/' .. x .. '" encountered.') end
    \\    return 'repaired invoke'
    \\end,
    \\fail_probe = function() error('fixture failure') end,
    \\redirect_tail = function()
    \\    local page = mw.title.getCurrentTitle()
    \\    assert(page.prefixedText == 'BrokenAlias')
    \\    assert(page:getContent() == '#REDIRECT [[Absent article|{{#invoke:IntegrationForms|fail_probe}}]]\n{{#invoke:IntegrationForms|redirect_tail}}')
    \\    return 'alias tail from original source'
    \\end,
    \\random_probe = function(frame) return math.random(1, 10), math.random(1, 10) end,
    \\render_dictionary_fixture = function(frame)
    \\    local auxiliary_title = mw.title.new('Appendix:IntegrationFixture')
    \\    assert(auxiliary_title:getContent() == 'a real auxiliary source page' and auxiliary_title.content == auxiliary_title:getContent())
    \\    assert(string.find(mw.title.new('Template:forms-alias'):getContent(), '#REDIRECT', 1, true))
    \\    assert(string.find(mw.title.new('SharedAlias'):getContent(), '#REDIRECT', 1, true))
    \\    local shared_alias = mw.title.new('SharedAlias')
    \\    assert(shared_alias.isRedirect and shared_alias.redirectTarget.prefixedText == 'Shared')
    \\    assert(shared_alias.redirectTarget.fragment == 'é')
    \\    assert(mw.title.new('Template:forms-alias').redirectTarget.fragment == 'Forms')
    \\    assert(shared_alias.id == 24 and shared_alias.redirectTarget.id == 23)
    \\    assert(mw.title.new('rat').contentModel == 'wikitext')
    \\    assert(mw.title.new('rat').isContentPage and not mw.title.new('Appendix:IntegrationFixture').isContentPage and not mw.title.new('Template:show-forms').isContentPage)
    \\    assert(not mw.title.new('rat').isExternal and mw.title.new('rat').isLocal)
    \\    local seen_namespaces, namespace_count = {}, 0
    \\    for id, namespace in next, mw.site.namespaces do
    \\        assert(type(id) == 'number' and not seen_namespaces[namespace])
    \\        seen_namespaces[namespace], namespace_count = true, namespace_count + 1
    \\    end
    \\    assert(namespace_count > 30)
    \\    assert(mw.site.namespaces.Template == mw.site.namespaces[10])
    \\    assert(mw.site.namespaces.user_talk == mw.site.namespaces[3])
    \\    assert(mw.site.namespaces.Special.isCapitalized and mw.site.namespaces.User.isCapitalized)
    \\    assert(not mw.site.namespaces[0].isCapitalized and not mw.site.namespaces.Template.isCapitalized)
    \\    local user_title = mw.title.new('User:example')
    \\    assert(user_title.prefixedText == 'User:Example' and user_title:inNamespace('User') and user_title:inNamespace(2) and not user_title:inNamespace('Module'))
    \\    assert(mw.title.new('User:ǰfoo').prefixedText == 'User:J̌foo')
    \\    assert(mw.title.new('User:ßeta').prefixedText == 'User:ßeta')
    \\    assert(mw.title.new('Template:example').prefixedText == 'Template:example')
    \\    assert(mw.title.makeTitle(2, 'example').prefixedText == 'User:Example')
    \\    local parameters_title = mw.title.new('Module:parameters')
    \\    local parameters_track_title = mw.title.new('Module:parameters/track')
    \\    assert(parameters_track_title:isSubpageOf(parameters_title) and not parameters_title:isSubpageOf(parameters_track_title))
    \\    local interwiki_ok = pcall(mw.title.new, 'w:Example')
    \\    assert(not interwiki_ok)
    \\    assert(mw.title.new('Module:IntegrationForms').contentModel == 'Scribunto')
    \\    assert(mw.title.new('Module:IntegrationForms', 10).prefixedText == 'Module:IntegrationForms')
    \\    assert(mw.title.makeTitle(10, 'Module:IntegrationForms').prefixedText == 'Template:Module:IntegrationForms')
    \\    local archive_title = mw.title.makeTitle('Wiktionary', 'Word of the day/Archive/2026/September', '17')
    \\    assert(archive_title.prefixedText == 'Wiktionary:Word of the day/Archive/2026/September' and archive_title.fragment == '17' and archive_title.fullText == 'Wiktionary:Word of the day/Archive/2026/September#17')
    \\    assert(mw.title.new('Foo&amp;Bar').prefixedText == 'Foo&Bar')
    \\    assert(mw.title.new('Module&#58;IntegrationForms', 10).prefixedText == 'Module:IntegrationForms')
    \\    assert(mw.title.makeTitle(0, 'Foo&amp;Bar') == nil)
    \\    assert(mw.title.new('Foo&amp;amp;Bar') == nil)
    \\    assert(mw.title.new('  foo__  bar  ').prefixedText == 'foo bar')
    \\    assert(mw.title.new(':foo', 10).prefixedText == 'foo')
    \\    assert(mw.title.new('Template : Foo').prefixedText == 'Template:Foo')
    \\    assert(mw.title.new('foo[bar') == nil and mw.title.new('foo%20bar') == nil and mw.title.new('foo/../bar') == nil)
    \\    assert(mw.title.new('Cafe&#x301;').prefixedText == 'Café')
    \\    local bad_namespace = pcall(mw.title.new, 'Thing', 'not-a-namespace')
    \\    assert(not bad_namespace)
    \\    assert(mw.title.new('Module:DefinitelyMissing').contentModel == 'Scribunto')
    \\    assert(mw.title.new('User:Example/common.css').contentModel == 'css')
    \\    assert(mw.hash.hashValue('md5', 'abc') == '900150983cd24fb0d6963f7d28e17f72')
    \\    assert(mw.ustring.upper('straße ﬃ') == 'STRASSE FFI')
    \\    assert(mw.ustring.lower('İ') == 'i̇')
    \\    assert(mw.text.truncate('wako', -2, '') == 'ko')
    \\    local zwsp = mw.ustring.char(0x200B)
    \\    local trimmed, count = mw.text.trim(zwsp .. ' “અંતરિયાળ” ' .. zwsp, '%s' .. zwsp)
    \\    assert(trimmed == '“અંતરિયાળ”' and count == nil and mw.ustring.isutf8(trimmed))
    \\    assert(mw.text.trim('નથી', '%s' .. zwsp) == 'નથી')
    \\    assert(mw.text.decode('can&#39;t &amp; stay') == [[can't & stay]])
    \\    local official_uri = mw.uri.new('https://main.knesset.gov.il/apps/smartprotocol/session/123/456?itemid=7')
    \\    assert(mw.uri.validate(official_uri))
    \\    assert(official_uri.protocol == 'https' and official_uri.host == 'main.knesset.gov.il')
    \\    assert(official_uri.path == '/apps/smartprotocol/session/123/456' and official_uri.query.itemid == '7')
    \\    assert(type(mw.site.stats.pagesInCategory) == 'function' and type(mw.site.stats.pagesInNamespace) == 'function' and type(mw.site.stats.usersInGroup) == 'function')
    \\    local stats_ok = pcall(function() return mw.site.stats.pages end)
    \\    assert(not stats_ok)
    \\    assert(type(mw.wikibase.getEntityIdForTitle) == 'function')
    \\    local wikibase_ok = pcall(mw.wikibase.getEntityIdForTitle, 'cat')
    \\    assert(not wikibase_ok)
    \\    assert(type(mw.ext.data.get) == 'function')
    \\    local jsonconfig_ok = pcall(mw.ext.data.get, 'Unicode/data')
    \\    assert(not jsonconfig_ok)
    \\    local main_message = mw.message.new('mainpage')
    \\    assert(main_message:exists() and not main_message:isBlank() and not main_message:isDisabled())
    \\    assert(main_message:plain() == '{{ns:Project}}:Main Page' and tostring(main_message) == '{{ns:Project}}:Main Page')
    \\    assert(frame:preprocess(main_message:plain()) == 'Wiktionary:Main Page')
    \\    local missing_message = mw.message.new('definitely-missing-message')
    \\    assert(not missing_message:exists() and missing_message:isBlank() and missing_message:isDisabled())
    \\    assert(missing_message:plain() == '⧼definitely-missing-message⧽')
    \\    assert(mw.message.newRawMessage('raw $1 / $2', 'value', 7):plain() == 'raw value / 7')
    \\    assert(tostring(mw.html.create('div'):tag('br'):allDone()) == '<div><br /></div>')
    \\    assert(mw.text.encode('a&b') == 'a&amp;b')
    \\    assert(mw.text.tag('div', {class = 'chart'}, 'x') == '<div class=\"chart\">x</div>')
    \\    assert(mw.text.tag('div', {class = 'chart'}) == '<div class=\"chart\">')
    \\    local strip_marker = frame:extensionTag('nowiki', 'hidden')
    \\    assert(mw.text.killMarkers('a' .. strip_marker .. 'b') == 'ab')
    \\    assert(frame:preprocess('{{#len:é猫}}') == '2')
    \\    assert(frame:preprocess('{{ucfirst:ßeta}}|{{ucfirst:ǰfoo}}|{{lcfirst:Éclair}}') == 'ßeta|J̌foo|éclair')
    \\    local json_value = mw.text.jsonDecode('{"x":[1,2]}', mw.text.JSON_TRY_FIXING)
    \\    assert(json_value.x[2] == 2 and mw.text.jsonEncode(json_value) == '{"x":[1,2]}')
    \\    local json_data = mw.loadJsonData('Module:IntegrationFormsData.json')
    \\    assert(json_data.cuts[2] == 2 and json_data.nested.ok)
    \\    assert(json_data == mw.loadJsonData('Module:IntegrationFormsData.json'))
    \\    local json_write_ok = pcall(function() json_data.cuts[1] = 9 end)
    \\    assert(not json_write_ok)
    \\    assert(mw.getContentLanguage():uc('straße ﬃ') == 'STRASSE FFI')
    \\    assert(mw.getContentLanguage():lc('ÉCLAIR İ ΣΊΣΥΦΟΣ') == 'éclair i̇ σίσυφος')
    \\    assert(mw.getContentLanguage():ucfirst('hello') == 'Hello')
    \\    assert(mw.getContentLanguage():ucfirst('éclair') == 'Éclair')
    \\    assert(mw.getContentLanguage():ucfirst('ßeta') == 'ßeta')
    \\    assert(mw.getLanguage('it'):ucfirst('istanza') == 'Istanza')
    \\    assert(mw.getLanguage('it'):ucfirst('ǰfoo') == 'J̌foo')
    \\    local locale_registry_ok, locale_registry_known = pcall(mw.language.isKnownLanguageTag, 'fr')
    \\    assert(locale_registry_ok and locale_registry_known == false and mw.language.isKnownLanguageTag('en'))
    \\    local batch = mw.title.newBatch({'rat', 'definitely-not-a-real-entry'}):lookupExistence():getTitles()
    \\    assert(batch[1].exists and not batch[2].exists)
    \\    local media = mw.title.new('Media:Remote.svg')
    \\    assert(media.prefixedText == 'Media:Remote.svg')
    \\    local media_ok = pcall(function() return media.exists end)
    \\    assert(not media_ok)
    \\    local media_batch = mw.title.newBatch({'Media:Remote.svg'}):lookupExistence():getTitles()
    \\    local media_batch_ok = pcall(function() return media_batch[1].exists end)
    \\    assert(not media_batch_ok)
    \\    local child = frame:newChild{args = {x = 'child-frame', [1] = 7, flag = false}}
    \\    assert(child:getTitle() == frame:getTitle() and child:getParent() == frame and child.args.x == 'child-frame' and child.args[1] == '7' and child.args.flag == '')
    \\    local pinned_now = os.time()
    \\    assert(os.date('!%Y', pinned_now) == frame:preprocess('{{CURRENTYEAR}}'))
    \\    assert(os.date('!%Y%m%d%H%M%S', pinned_now) == frame:preprocess('{{CURRENTTIMESTAMP}}'))
    \\    local normalized_time = {year = 2024, month = 13, day = 1}
    \\    assert(os.date('!%Y-%m-%d %H:%M', os.time(normalized_time)) == '2025-01-01 12:00')
    \\    local rnd_a, rnd_b = require('Module:IntegrationForms').random_probe(frame)
    \\    assert(rnd_a == 9 and rnd_b == 4)
    \\    local xp_ok, xp_value = xpcall(function() error('xp') end, function(err) return 'handled:' .. err end)
    \\    assert(not xp_ok and xp_value == 'handled:xp')
    \\    local xp_success, xp_left, xp_right = xpcall(function() return 'left', 7 end, function(err) return err end)
    \\    assert(xp_success and xp_left == 'left' and xp_right == 7)
    \\    local protected_effects = 0
    \\    local function protected_tail() protected_effects = protected_effects + 1; return 9 end
    \\    local function protected_values() return 7, protected_tail() end
    \\    local protected_status = pcall(protected_values)
    \\    pcall(protected_values)
    \\    assert(protected_status and protected_effects == 2)
    \\    local late_ok, late_error = pcall(function() return 7, error(nil) end)
    \\    assert(not late_ok and late_error == nil)
    \\    local handled_count = 0
    \\    local function protected_handler(err) assert(err == nil); handled_count = handled_count + 1; return {}, 99 end
    \\    xpcall(function() error(nil) end, protected_handler)
    \\    local handled_status = xpcall(function() error(nil) end, protected_handler)
    \\    assert(not handled_status and handled_count == 2)
    \\    local handler_ok, handler_error = xpcall(function() error('body') end, function() return 7, error('handler tail') end)
    \\    assert(not handler_ok and handler_error == 'error in error handling')
    \\    assert(frame:callParserFunction{ name = '#invoke', args = {'IntegrationForms', 'frame_probe', x = 'frame-parser'} } == 'frame-parser')
    \\    assert(frame:callParserFunction{ name = '#tag:syntaxhighlight', args = {'x', lang = 'text'} } == '<syntaxhighlight lang="text">x</syntaxhighlight>')
    \\    assert(frame:callParserFunction{ name = '#tag', args = {'ref', 'body', 'name=n'} } == '<ref name="n">body</ref>')
    \\    assert(mw.title.new('rat'):fullUrl({action = 'view'}, 'https') == 'https://en.wiktionary.org/w/index.php?title=rat&action=view')
    \\    assert(mw.title.new('rat').exists)
    \\    assert(mw.title.new('rat').redirectTarget == false)
    \\    assert(string.find(mw.title.new('rat'):getContent(), 'Another rodent', 1, true))
    \\    local missing_entry = mw.title.new('definitely-not-a-real-entry')
    \\    assert(not missing_entry.exists and missing_entry.content == false and missing_entry:getContent() == nil)
    \\    for _, missing_title in ipairs({'Definitely absent template', 'User:Absent'}) do
    \\        local ok, err = pcall(function() return frame:expandTemplate{title = missing_title} end)
    \\        assert(not ok and err == 'expandTemplate: template "' .. missing_title .. '" does not exist')
    \\    end
    \\    local word = frame.args[1]
    \\    local plural = forms[word]
    \\    frame:callParserFunction("DISPLAYTITLE", "''" .. word .. "''")
    \\    return "'''"..word.."''' (plural ''"..plural.."'')\n\n" ..
    \\        "<table><caption>Forms from native Lua</caption><tr><td>"..plural.."</td></tr></table>\n"
    \\end }
;
const legacy_vararg_source =
    \\local export = {}
    \\_G.arg = 'module-global'
    \\assert(arg == 'module-global')
    \\local function pack(first, ...) return arg end
    \\local function two_fixed(first, second, ...) return arg end
    \\local function shadow_parameter(arg, ...) return arg end
    \\local function capture(...)
    \\    local function getter() return arg end
    \\    return getter
    \\end
    \\local function shadow_local(...)
    \\    local saved = arg
    \\    local arg = 'body-local'
    \\    return saved, arg
    \\end
    \\local function modern(...)
    \\    local first = ...
    \\    return arg, first
    \\end
    \\local function suppressed(...)
    \\    if false then return ... end
    \\    return arg
    \\end
    \\local function nested(...)
    \\    local function inner(...) return ... end
    \\    assert(inner('inner') == 'inner')
    \\    return arg
    \\end
    \\local function factory(...)
    \\    local function rebind(value) arg = value end
    \\    local function get() return arg end
    \\    return rebind, get
    \\end
    \\function export.run()
    \\    local empty = pack()
    \\    assert(type(empty) == 'table' and empty.n == 0 and next(empty) == 'n')
    \\    assert(two_fixed('only-one').n == 0)
    \\    local holes = pack('fixed', 'extra', nil, nil)
    \\    assert(holes.n == 3 and holes[1] == 'extra' and holes[2] == nil and holes[3] == nil)
    \\    assert(pack('fixed', 'extra') ~= pack('fixed', 'extra'))
    \\    local shadowed = shadow_parameter('named-arg', 'extra')
    \\    assert(shadowed.n == 1 and shadowed[1] == 'extra')
    \\    local getter = capture('captured', nil)
    \\    local captured = getter()
    \\    assert(captured.n == 2 and captured[1] == 'captured' and getter() == captured)
    \\    local saved, local_value = shadow_local('saved')
    \\    assert(saved.n == 1 and saved[1] == 'saved' and local_value == 'body-local')
    \\    local absent, first = modern('first', 'second')
    \\    assert(absent == nil and first == 'first' and suppressed('extra') == nil)
    \\    assert(nested('outer').n == 1 and nested('outer')[1] == 'outer')
    \\    local rebind, get = factory('before')
    \\    local initial = get()
    \\    assert(initial.n == 1 and initial[1] == 'before')
    \\    rebind('after')
    \\    assert(get() == 'after' and initial[1] == 'before')
    \\    local mt = {__index = function(...) return arg[1].stored .. arg[2] end}
    \\    assert(setmetatable({stored='receiver:'}, mt).missing == 'receiver:missing')
    \\    local mt_one = {__index = function(self, ...) return self.stored .. arg[1] end}
    \\    assert(setmetatable({stored='one:'}, mt_one).missing == 'one:missing')
    \\    local old_select, old_table = select, table
    \\    select = function() error('mutable select must not implement arg') end
    \\    table = {}
    \\    local independent = pack('fixed', 'extra', nil)
    \\    select, table = old_select, old_table
    \\    assert(independent.n == 2 and independent[1] == 'extra')
    \\    -- Pinned AF Skripnutsgoed.tag_text bold path: tag_attr has no ... expression.
    \\    local function class_attr(classes)
    \\        table.insert(classes, 1, 'Latn')
    \\        return 'class="' .. table.concat(classes, ' ') .. '"'
    \\    end
    \\    local function tag_attr(...)
    \\        return class_attr(arg) .. ' lang="eo"'
    \\    end
    \\    local rendered = '<b ' .. tag_attr() .. '>reĝo</b>'
    \\    assert(rendered == '<b class="Latn" lang="eo">reĝo</b>')
    \\    assert(_G.arg == 'module-global')
    \\    return 'legacy varargs verified'
    \\end
    \\return export
;

const template_source =
    "<includeonly>{{#invoke:IntegrationForms|render_dictionary_fixture|{{{1}}}}}</includeonly>" ++
    "<noinclude>Documentation must not leak.</noinclude>";

const Page = struct { title: []const u8, ns: u16, id: u32, body: []const u8, user: []const u8 = "Fixture editor", redirect: ?[]const u8 = null, model: ?[]const u8 = null };
fn xml(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |ch| switch (ch) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        else => try w.writeByte(ch),
    };
}

fn writeFixture(io: std.Io, a: std.mem.Allocator, path: []const u8) !void {
    var large_static: std.Io.Writer.Allocating = .init(a);
    defer large_static.deinit();
    try large_static.writer.writeAll("return {");
    for (0..130) |index|
        try large_static.writer.print("k{d}={{{d},'v{d}'}},", .{ index, index, index });
    try large_static.writer.writeByte('}');

    const pages = [_]Page{
        .{ .title = "Category:Integration categories", .ns = 14, .id = 29, .body = "Category root" },
        .{ .title = "User:Fixture/Forms", .ns = 2, .id = 27, .body = "<noinclude>private documentation</noinclude><includeonly>{{/Child|{{{word}}}}}</includeonly>" },
        .{ .title = "User:Fixture/Forms/Child", .ns = 2, .id = 28, .body = "<templatestyles src=\"Template:forms.css\" /><div class=\"NavFrame\">\n{| class=\"wikitable\"\n| user-space inflection {{{1}}}\n|}\n</div>" },
        .{ .title = "mouse", .ns = 0, .id = 20, .body = source },
        .{ .title = "StyledHeadingWitness", .ns = 0, .id = 34, .body = styled_heading_source },
        .{ .title = "rat", .ns = 0, .id = 22, .body = "==English==\n===Noun===\n# Another rodent.\n", .user = "Rat editor" },
        .{ .title = "Shared", .ns = 0, .id = 23, .body = "shared main transclusion" },
        .{ .title = "SharedAlias", .ns = 0, .id = 24, .body = "#REDIRECT [[Shared#é]]", .redirect = "Shared" },
        .{ .title = "BrokenAlias", .ns = 0, .id = 5000, .body = "#REDIRECT [[Absent article|{{#invoke:IntegrationForms|fail_probe}}]]\n{{#invoke:IntegrationForms|redirect_tail}}", .redirect = "Absent article" },
        .{ .title = "Wiktionary:Sandbox", .ns = 4, .id = 25, .body = "project namespace transclusion" },
        .{ .title = "MediaWiki:Mainpage", .ns = 8, .id = 26, .body = "{{ns:Project}}:Main Page" },
        .{ .title = "Appendix:IntegrationFixture", .ns = 100, .id = 21, .body = "a real auxiliary source page" },
        .{ .title = "Template:show-forms", .ns = 10, .id = 10, .body = template_source },
        .{ .title = "Template:repair-parent", .ns = 10, .id = 17, .body = "{{#invoke:IntegrationForms|repair_parent_probe}}" },
        .{ .title = "Template:forms-alias", .ns = 10, .id = 11, .body = "#REDIRECT [[Template:show-forms#Forms]]", .redirect = "Template:show-forms" },
        .{ .title = "Template:Template:nested", .ns = 10, .id = 12, .body = "nested namespace retained" },
        .{ .title = "Template:nested", .ns = 10, .id = 13, .body = "ordinary namespace distinct" },
        .{ .title = "Template:نط:10", .ns = 10, .id = 31, .body = "English ordinary namespace template" },
        .{ .title = "Module:IntegrationNullableShape", .ns = 828, .id = 33, .body = nullable_shape_module_source },
        .{ .title = "Module:IntegrationForms", .ns = 828, .id = 1, .body = module_source },
        .{ .title = "Module:IntegrationLegacyVarargs", .ns = 828, .id = 32, .body = legacy_vararg_source },
        .{ .title = "Module:IntegrationExports", .ns = 828, .id = 30, .body = "return {ok=function() return 'OK' end, value=17, callable=setmetatable({}, {__call=function() return 'BAD' end})}" },
        .{ .title = "Module:IntegrationSynth", .ns = 828, .id = 8, .body = "local answer = 42; local export = { kind = 'mixed', nested = { ok = true } }; local alias = export; alias.answer = answer; function alias.run(x) if type(x) == 'table' then return 'synth:' .. x.args[1] end; return 'synth:' .. x end; return export" },
        .{ .title = "Module:IntegrationPureData", .ns = 828, .id = 9, .body = "local root = {}; root.alpha = {1, 2}; root.beta = { ok = true }; local alias = root.beta; alias.extra = 'x'; return root" },
        .{ .title = "Module:IntegrationPureDataProbe", .ns = 828, .id = 14, .body = "local pure = require('Module:IntegrationPureData'); return { run = function() return pure.beta.extra end }" },
        .{ .title = "Module:IntegrationCapturedRoot", .ns = 828, .id = 15, .body = "local missing = nil; local enabled = false; local count = 7; local data; local function run(x) if missing == nil and not enabled and count == 7 then return data .. x end; return 'bad' end; data = 'captured:'; return run" },
        .{ .title = "Module:IntegrationCapturedProbe", .ns = 828, .id = 16, .body = "local captured = require('Module:IntegrationCapturedRoot'); return { run = function() return captured('forked') end }" },
        .{ .title = "Module:languages/canonical names", .ns = 828, .id = 3, .body = "return { [\"English\"] = \"en\" }" },
        .{ .title = "Module:IntegrationFormsData", .ns = 828, .id = 2, .body = "return { mouse = 'mice' }" },
        .{ .title = "Module:IntegrationPoison", .ns = 828, .id = 7, .body = "next = 'poison'; return { probe = function() return next end }" },
        .{ .title = "Module:IntegrationSharedReader", .ns = 828, .id = 7001, .body = invocation_shared_reader_source },
        .{ .title = "Module:IntegrationSharedBroken", .ns = 828, .id = 7002, .body = "integration_shared_value = 'written before failure'; error('shared initializer failure')" },
        .{ .title = "Module:IntegrationSharedNil", .ns = 828, .id = 7003, .body = "integration_shared_loads = (integration_shared_loads or 0) + 1; return nil" },
        .{ .title = "Module:IntegrationLargeStatic", .ns = 828, .id = 6, .body = large_static.written() },
        .{ .title = "Module:IntegrationFormsData.json", .ns = 828, .id = 5, .body = "{\"cuts\":[1,2],\"nested\":{\"ok\":true}}", .model = "json" },
        .{ .title = "Module:IntegrationFormsAlias", .ns = 828, .id = 4, .body = "#REDIRECT [[Module:IntegrationFormsData]]", .redirect = "Module:IntegrationFormsData" },
    };
    try writePages(io, a, path, &pages);
}

fn writePages(io: std.Io, a: std.mem.Allocator, path: []const u8, pages: []const Page) !void {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("<mediawiki>\n");
    for (pages) |page| {
        try w.print("<page><title>{s}</title><ns>{d}</ns><id>{d}</id>", .{ page.title, page.ns, page.id });
        if (page.redirect) |target| try w.print("<redirect title=\"{s}\"/>", .{target});
        try w.print("<revision><id>{d}</id><timestamp>2024-03-04T05:06:07Z</timestamp><contributor><username>", .{page.id + 100});
        try xml(w, page.user);
        const model = page.model orelse if (page.ns == 828 and page.redirect == null) "Scribunto" else "wikitext";
        try w.print("</username></contributor><model>{s}</model><text>", .{model});
        try xml(w, page.body);
        try w.writeAll("</text></revision></page>\n");
    }
    try w.writeAll("</mediawiki>\n");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
}

const Harness = struct {
    a: std.mem.Allocator,
    io: std.Io,
    checks: usize = 0,

    fn run(self: *Harness, argv: []const []const u8, expected: u8) ![]const u8 {
        const result = try std.process.run(self.a, self.io, .{
            .argv = argv,
            .stdout_limit = .limited(16 * 1024 * 1024),
            .stderr_limit = .limited(4 * 1024 * 1024),
            .timeout = (std.Io.Timeout{ .duration = .{ .raw = .fromSeconds(180), .clock = .awake } }).toDeadline(self.io),
        });
        if (result.term != .exited or result.term.exited != expected) {
            std.debug.print("bundle integration child failed: {any}, expected {d}\n{s}\n{s}\n", .{
                result.term, expected, result.stdout, result.stderr,
            });
            return error.ChildFailed;
        }
        self.checks += 1;
        return result.stdout;
    }

    fn require(self: *Harness, ok: bool, label: []const u8) !void {
        if (ok) return;
        std.debug.print("bundle integration assertion failed after {d} checks: {s}\n", .{ self.checks, label });
        return error.AssertionFailed;
    }

    fn requireTimeout(self: *Harness, argv: []const []const u8) !void {
        const result = try std.process.run(self.a, self.io, .{
            .argv = argv,
            .stdout_limit = .limited(1024 * 1024),
            .stderr_limit = .limited(1024 * 1024),
            .timeout = (std.Io.Timeout{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } }).toDeadline(self.io),
        });
        try self.require(result.term == .exited and result.term.exited == 1, "timeout fixture exits with failure");
        try self.require(std.mem.indexOf(u8, result.stderr, "error=Timeout") != null, "timeout fixture reached actual page expansion deadline");
        self.checks += 1;
    }
};

fn exists(io: std.Io, path: []const u8) bool {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    file.close(io);
    return true;
}

// Fake transport workers intentionally have no dump/index; their fixed identity
// is protocol test input, never an authenticated production page.
const transport_probe_identity: expander.PageIdentity = .{ .index_offset = 0, .page_id = 1, .revision_id = 1, .namespace = 0 };

// Real native-worker fixtures use their generated index row and actual IDs.
// This bounded fixture-only scan adds no production lookup or startup index.
fn fixturePageIdentity(io: std.Io, a: std.mem.Allocator, root: []const u8, ordinal: u64, title: []const u8) !expander.PageIdentity {
    const dump_index = @import("wikimedia_dump");
    const path = try std.fs.path.join(a, &.{ root, "page-index.tsv" });
    defer a.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(32 * 1024 * 1024));
    defer a.free(bytes);
    const kind = dump_index.pageIndexKind(bytes);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var next: u64 = 0;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const row_ordinal = next;
        next += 1;
        if (row_ordinal != ordinal) continue;
        const row = try dump_index.parsePageIndexLine(kind, line);
        if (!std.mem.eql(u8, row.title, title)) return error.InvalidPageIndex;
        return .{ .index_offset = @intCast(@intFromPtr(line.ptr) - @intFromPtr(bytes.ptr)), .page_id = row.page_id, .revision_id = row.revision_id, .namespace = row.ns };
    }
    return error.InvalidPageIndex;
}

fn deadlineProbe(io: std.Io, a: std.mem.Allocator, dir: []const u8) !void {
    var worker = expander.Worker.init(io, dir, "tail", "missing-dump.xml");
    worker.startup_timeout_ms = 100;
    defer worker.deinit();
    try std.testing.expectError(error.StartupTimeout, worker.expand(a, 0, transport_probe_identity, "probe", "==English==\n"));
}

fn startupHandshakeProbe(h: *Harness, dir: []const u8) !void {
    const script = try std.fs.path.join(h.a, &.{ dir, "startup-expander.py" });
    const mode_path = try std.fs.path.join(h.a, &.{ dir, "startup-mode" });
    const count_path = try std.fs.path.join(h.a, &.{ dir, "startup-count" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = script, .data =
        \\#!/usr/bin/env python3
        \\import struct, sys, time
        \\from pathlib import Path
        \\root=Path(__file__).parent
        \\mode=(root/'startup-mode').read_text().strip()
        \\attempt=int((root/'startup-count').read_text())+1
        \\(root/'startup-count').write_text(str(attempt))
        \\def exact(n):
        \\    out=bytearray()
        \\    while len(out)<n:
        \\        part=sys.stdin.buffer.read(n-len(out))
        \\        if not part:return None
        \\        out.extend(part)
        \\    return bytes(out)
        \\def send(body):
        \\    sys.stdout.buffer.write(struct.pack('<I',len(body)+9)+b'\x85'+body);sys.stdout.buffer.flush()
        \\    sys.stdout.buffer.write(struct.pack('<Q',time.process_time_ns()));sys.stdout.buffer.flush()
        \\def burn(seconds):
        \\    end=time.process_time_ns()+int(seconds*1_000_000_000)
        \\    while time.process_time_ns()<end:pass
        \\output=b'==English==\n# startup recovered\n'
        \\reply=b'\x00'+struct.pack('<II',len(output),0)+b'\x00'+output
        \\first=True
        \\while True:
        \\    head=exact(4)
        \\    if head is None:break
        \\    body=exact(struct.unpack('<I',head)[0])
        \\    if body is None:break
        \\    assert body and body[0]==5
        \\    if first:
        \\        if mode=='missing':time.sleep(5);break
        \\        if mode=='wrong':send(b'\x03\x00');break
        \\        if mode=='before-ready':send(reply);break
        \\        if mode=='startup-oom' and attempt==1:
        \\            stage=b'assets';name=b'OutOfMemory'
        \\            send(b'\x01'+struct.pack('<III',len(stage),len(name),0)+stage+name);break
        \\        if mode in ('cold','startup-oom') or (mode in ('retry-startup','retry-budget') and attempt==2):time.sleep(0.8)
        \\        send(b'\x03');first=False
        \\        if mode=='duplicate':send(b'\x03');break
        \\    elif mode=='warm-duplicate':send(b'\x03');break
        \\    if mode=='page-idle':time.sleep(0.8)
        \\    if mode=='page-stall':burn(5);break
        \\    if mode in ('retry-startup','retry-budget'):
        \\        burn(0.1 if mode=='retry-startup' else 0.3)
        \\        if attempt==1:
        \\            stage=b'expand';name=b'OutOfMemory'
        \\            send(b'\x01'+struct.pack('<III',len(stage),len(name),0)+stage+name);break
        \\    send(reply)
        \\
    });
    _ = try h.run(&.{ "chmod", "755", script }, 0);
    const cases = [_]struct { mode: []const u8, expected: ?anyerror }{
        .{ .mode = "cold", .expected = null },
        .{ .mode = "startup-oom", .expected = null },
        .{ .mode = "retry-startup", .expected = null },
        .{ .mode = "retry-budget", .expected = error.ColdRetryFailed },
        .{ .mode = "page-stall", .expected = error.Timeout },
        .{ .mode = "page-idle", .expected = null },
        .{ .mode = "missing", .expected = error.StartupTimeout },
        .{ .mode = "wrong", .expected = error.InvalidResponse },
        .{ .mode = "before-ready", .expected = error.InvalidResponse },
        .{ .mode = "duplicate", .expected = error.InvalidResponse },
        .{ .mode = "warm-duplicate", .expected = null },
    };
    for (cases) |case| {
        try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = mode_path, .data = case.mode });
        try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = count_path, .data = "0" });
        var worker = expander.Worker.init(h.io, dir, script, "missing-dump.xml");
        defer worker.deinit();
        worker.startup_timeout_ms = if (std.mem.eql(u8, case.mode, "missing")) 200 else 10_000;
        worker.timeout_ms = 500;
        const probe_title = try std.fmt.allocPrint(h.a, "startup-probe-{s}", .{case.mode});
        if (case.expected) |err| {
            try std.testing.expectError(err, worker.expand(h.a, 0, transport_probe_identity, probe_title, "==English==\n"));
            try h.require(worker.child == null, "startup or page protocol failure retires its worker");
        } else {
            const value = (try worker.expand(h.a, 0, transport_probe_identity, probe_title, "==English==\n")).?;
            try std.testing.expectEqualStrings("==English==\n# startup recovered\n", value.source);
            try h.require(worker.ready_received, "successful generation completed the strict ready handshake");
            if (std.mem.eql(u8, case.mode, "warm-duplicate")) {
                try std.testing.expectError(error.InvalidResponse, worker.expand(h.a, 1, transport_probe_identity, probe_title, "==English==\n"));
                try h.require(worker.child == null, "a warm duplicate ready retires the worker");
            } else {
                _ = (try worker.expand(h.a, 1, transport_probe_identity, probe_title, "==English==\n")).?;
                const expected_generation: u64 = if (std.mem.eql(u8, case.mode, "startup-oom") or std.mem.eql(u8, case.mode, "retry-startup")) 2 else 1;
                try h.require(worker.generation == expected_generation, "warm page reuses the ready generation without another handshake");
                try h.require(worker.oom_retry_attempts == expected_generation - 1, "startup OOM permits exactly one cold replacement");
            }
        }
    }
}

fn writeFailureExpander(h: *Harness, script: []const u8, stage: []const u8, error_name: []const u8, detail: []const u8, make_executable: bool) !void {
    var text: std.Io.Writer.Allocating = .init(h.a);
    defer text.deinit();
    try text.writer.writeAll(
        \\#!/usr/bin/env python3
        \\import struct, sys, time
        \\def exact(n):
        \\    out=bytearray()
        \\    while len(out)<n:
        \\        part=sys.stdin.buffer.read(n-len(out))
        \\        if not part:raise EOFError('incomplete fixture request')
        \\        out.extend(part)
        \\    return bytes(out)
        \\head=exact(4)
        \\size=struct.unpack('<I',head)[0]
        \\assert 0<size<=32*1024*1024
        \\request=exact(size)
        \\assert request and request[0]==5
        \\def send(body):
        \\    sys.stdout.buffer.write(struct.pack('<I',len(body)+9)+b'\x85'+body);sys.stdout.buffer.flush()
        \\    sys.stdout.buffer.write(struct.pack('<Q',time.process_time_ns()));sys.stdout.buffer.flush()
        \\
    );
    // Hex encoding keeps each exact stage/error/detail byte in the fixture.
    for ([_][]const u8{ stage, error_name, detail }, [_][]const u8{ "stage", "name", "detail" }) |value, field| {
        try text.writer.print("{s}=bytes.fromhex('", .{field});
        for (value) |byte| try text.writer.print("{x:0>2}", .{byte});
        try text.writer.writeAll("')\n");
    }
    try text.writer.writeAll("send(b'\\x03')\nsend(b'\\x01'+struct.pack('<III',len(stage),len(name),len(detail))+stage+name+detail)\n");
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = script, .data = text.written() });
    if (make_executable) _ = try h.run(&.{ "chmod", "755", script }, 0);
}

fn failureMetadataProbe(h: *Harness, dir: []const u8) !void {
    const script = try std.fs.path.join(h.a, &.{ dir, "failure-expander.sh" });
    try writeFailureExpander(h, script, "x", "E", "d", true);
    var worker = expander.Worker.init(h.io, dir, script, "missing-dump.xml");
    defer worker.deinit();
    try std.testing.expectError(error.BundleInfrastructureFailed, worker.expand(h.a, 0, transport_probe_identity, "probe", "==English==\n"));
    const failure = worker.last_failure orelse return error.MissingFailureMetadata;
    try h.require(std.mem.eql(u8, failure.stage, "x"), "worker failure stage survives transport");
    try h.require(std.mem.eql(u8, failure.error_name, "E"), "worker failure error name survives transport");
    try h.require(std.mem.eql(u8, failure.detail, "d"), "worker failure detail survives transport");
    const closed_script = try std.fs.path.join(h.a, &.{ dir, "closed-expander.sh" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = closed_script, .data = "#!/bin/sh\ndd bs=4096 count=1 of=/dev/null 2>/dev/null\nexit 7\n" });
    _ = try h.run(&.{ "chmod", "755", closed_script }, 0);
    var closed = expander.Worker.init(h.io, dir, closed_script, "missing-dump.xml");
    defer closed.deinit();
    try std.testing.expectError(error.WorkerClosed, closed.expand(h.a, 17, transport_probe_identity, "closed-probe", "==English==\n"));
    try h.require(closed.child == null, "closed worker is reaped after bounded status capture");
}

fn coldRetryProbe(h: *Harness, blob_builder: []const u8, verifier: []const u8, root: []const u8, dump: []const u8, dir: []const u8) !void {
    const script = try std.fs.path.join(h.a, &.{ root, "dict-bundle-expander" });
    const mode_path = try std.fs.path.join(h.a, &.{ root, "retry-mode" });
    const count_path = try std.fs.path.join(h.a, &.{ root, "retry-count" });
    const pids_path = try std.fs.path.join(h.a, &.{ root, "retry-pids" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = script, .data =
        \\#!/usr/bin/env python3
        \\import os, struct, sys, time
        \\from pathlib import Path
        \\root = Path(__file__).parent
        \\mode = (root/'retry-mode').read_text().strip()
        \\attempt = int((root/'retry-count').read_text()) + 1
        \\(root/'retry-count').write_text(str(attempt))
        \\with (root/'retry-pids').open('a') as f: f.write(str(os.getpid())+'\n')
        \\def exact(n):
        \\    out = bytearray()
        \\    while len(out) < n:
        \\        part = sys.stdin.buffer.read(n-len(out))
        \\        if not part: return None
        \\        out.extend(part)
        \\    return bytes(out)
        \\def send(body):
        \\    sys.stdout.buffer.write(struct.pack('<I',len(body)+9)+b'\x85'+body);sys.stdout.buffer.flush()
        \\    sys.stdout.buffer.write(struct.pack('<Q',time.process_time_ns()));sys.stdout.buffer.flush()
        \\def burn(seconds):
        \\    end=time.process_time_ns()+int(seconds*1_000_000_000)
        \\    while time.process_time_ns()<end:pass
        \\def failure(name):
        \\    stage=b'expand'
        \\    return b'\x01'+struct.pack('<III',len(stage),len(name),0)+stage+name
        \\ready=False
        \\while True:
        \\    head=exact(4)
        \\    if head is None: break
        \\    body=exact(struct.unpack('<I',head)[0])
        \\    if body is None: break
        \\    assert body and body[0]==5
        \\    (root/('retry-request-'+str(attempt))).write_bytes(head+body)
        \\    if not ready:
        \\        send(b'\x03');ready=True
        \\    if mode=='semantic-initial': reply=failure(b'ExpectedSemanticError')
        \\    elif mode!='output-initial' and attempt==1: reply=failure(b'OutOfMemory')
        \\    elif mode=='oom': reply=failure(b'OutOfMemory')
        \\    elif mode=='semantic': reply=failure(b'ExpectedSemanticError')
        \\    elif mode=='missing-input': reply=failure(b'InterfaceMessageSnapshotMissing')
        \\    elif mode=='skip': reply=b'\x02'
        \\    elif mode=='malformed': reply=b'\xff'
        \\    elif mode=='eof': break
        \\    elif mode=='truncated':
        \\        sys.stdout.buffer.write(struct.pack('<I',21)+b'\x85\x00');sys.stdout.buffer.flush();break
        \\    elif mode=='timeout': burn(5);break
        \\    else:
        \\        output=b'==English==\n# recovered\n'; title=b'Recovered' if mode=='output' else b''
        \\        reply=b'\x00'+struct.pack('<II',len(output),len(title))+b'\x00'+output+title
        \\    send(reply)
        \\    if mode!='output-initial' and mode!='semantic-initial' and attempt==1: break
        \\
    });
    _ = try h.run(&.{ "chmod", "755", script }, 0);
    const input_source = "==English==\n# original input\n";
    const cases = [_]struct { mode: []const u8, expected: ?anyerror }{
        .{ .mode = "output", .expected = null },
        .{ .mode = "oom", .expected = error.OutOfMemory },
        .{ .mode = "semantic", .expected = error.ColdRetryFailed },
        .{ .mode = "missing-input", .expected = error.InterfaceMessageSnapshotMissing },
        .{ .mode = "skip", .expected = error.ColdRetryFailed },
        .{ .mode = "malformed", .expected = error.ColdRetryFailed },
        .{ .mode = "truncated", .expected = error.ColdRetryFailed },
        .{ .mode = "eof", .expected = error.ColdRetryFailed },
        .{ .mode = "timeout", .expected = error.ColdRetryFailed },
    };
    for (cases) |case| {
        try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = mode_path, .data = case.mode });
        try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = count_path, .data = "0" });
        try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = pids_path, .data = "" });
        var worker = expander.Worker.init(h.io, root, script, dump);
        defer worker.deinit();
        worker.now_unix = 1791072000;
        worker.timeout_ms = 1000;
        if (case.expected) |err| {
            try std.testing.expectError(err, worker.expand(h.a, 17, transport_probe_identity, "retry-probe", input_source));
            try h.require(worker.child == null and worker.oom_retry_failed == 1, "failed cold retry is terminal and reaped");
            if (std.mem.eql(u8, case.mode, "missing-input")) {
                try std.testing.expectEqualStrings("expand", worker.last_failure.?.stage);
                try std.testing.expectEqualStrings("InterfaceMessageSnapshotMissing", worker.last_failure.?.error_name);
            }
        } else {
            const output = (try worker.expand(h.a, 17, transport_probe_identity, "retry-probe", input_source)).?;
            try std.testing.expectEqualStrings("==English==\n# recovered\n", output.source);
            try std.testing.expectEqualStrings("Recovered", output.display_title.?);
            try h.require(worker.last_failure == null and worker.oom_retry_recovered == 1, "recovery clears stale failure metadata");
            const first = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ root, "retry-request-1" }), h.a, .limited(1024 * 1024));
            const second = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ root, "retry-request-2" }), h.a, .limited(1024 * 1024));
            try std.testing.expectEqualSlices(u8, first, second);
            const pids = try std.Io.Dir.cwd().readFileAlloc(h.io, pids_path, h.a, .limited(1024));
            var lines = std.mem.tokenizeScalar(u8, pids, '\n');
            const old = lines.next().?;
            const fresh = lines.next().?;
            try h.require(!std.mem.eql(u8, old, fresh), "OOM replacement has a distinct process");
            _ = (try worker.expand(h.a, 18, transport_probe_identity, "next-probe", input_source)).?;
            try h.require(worker.last_failure == null and worker.generation == 2, "subsequent page reuses only recovered healthy child");
        }
        try h.require(worker.oom_retry_attempts == 1 and worker.generation == 2, "remote OOM gets exactly one replacement attempt");
    }
    // Allocation failure in the parent is never mistaken for a remote OOM.
    for ([_]usize{ 0, 1 }) |fail_at| {
        try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = mode_path, .data = if (fail_at == 0) "output-initial" else "output" });
        try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = count_path, .data = "0" });
        var arena = std.heap.ArenaAllocator.init(h.a);
        defer arena.deinit();
        var failing = std.testing.FailingAllocator.init(arena.allocator(), .{ .fail_index = fail_at });
        var worker = expander.Worker.init(h.io, root, script, dump);
        defer worker.deinit();
        try std.testing.expectError(if (fail_at == 0) error.OutOfMemory else error.ColdRetryFailed, worker.expand(failing.allocator(), 17, transport_probe_identity, "allocation-probe", input_source));
        try h.require(worker.child == null and worker.oom_retry_attempts == fail_at, "local OOM never starts an extra recovery");
    }
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = mode_path, .data = "output-valid-display" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = count_path, .data = "0" });
    const output_root = try std.fs.path.join(h.a, &.{ dir, "recovered-dictionary" });
    _ = try h.run(&.{ blob_builder, dump, output_root, "--expander-root", root, "--workers", "1", "--now-unix", "1791072000" }, 0);
    _ = try h.run(&.{ verifier, output_root }, 0);
    const fallbacks = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ output_root, "fallback-pages.jsonl" }), h.a, .limited(1024));
    try h.require(fallbacks.len == 0, "recovered output never becomes fallback text");
    try h.require(exists(h.io, try std.fs.path.join(h.a, &.{ output_root, "page-coverage.json" })), "successful cold recovery has complete coverage");
    for ([_][]const u8{ "semantic", "skip", "malformed" }) |mode| {
        try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = mode_path, .data = mode });
        try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = count_path, .data = "0" });
        const failed_output = try std.fmt.allocPrint(h.a, "{s}/cold-failed-{s}", .{ dir, mode });
        _ = try h.run(&.{ blob_builder, dump, failed_output, "--expander-root", root, "--workers", "1" }, 1);
        try h.require(!exists(h.io, try std.fs.path.join(h.a, &.{ failed_output, "page-coverage.json" })), "unsuccessful cold replay cannot publish coverage");
    }
}

fn expansionFallbackProbe(h: *Harness, blob_builder: []const u8, verifier: []const u8, bin: []const u8, dir: []const u8) !void {
    const root = try std.fs.path.join(h.a, &.{ dir, "failure-root" });
    try std.Io.Dir.cwd().createDirPath(h.io, root);
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = try std.fs.path.join(h.a, &.{ root, "namespace-registry.tsv" }), .data = @import("namespace_registry").english_test_fixture });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = try std.fs.path.join(h.a, &.{ root, "manifest.jsonl" }), .data = "" });
    try std.Io.Dir.cwd().writeFile(h.io, .{
        .sub_path = try std.fs.path.join(h.a, &.{ root, "language-registry.tsv" }),
        .data = "# wikidict-language-registry-v2\n" ++
            "# content-language\ten\n" ++
            "# mediawiki\n" ++
            "en\tEnglish\ten\teng\n" ++
            "# iso-639-3\n",
    });
    const script = try std.fs.path.join(h.a, &.{ root, "dict-bundle-expander" });
    try writeFailureExpander(h, script, "expand", "E", "d", true);

    const dump = try std.fs.path.join(h.a, &.{ dir, "failure-page.txt" });
    const source_text = "==English==\n# source that must not become synthetic error text\n";
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = dump, .data = source_text });
    const page_index = try std.fs.path.join(h.a, &.{ root, "page-index.tsv" });
    const index_line = try std.fmt.allocPrint(h.a, "0\t{d}\tfailure-page\t\t1\t1\t20260901000000\t\twikitext\t0\t1\t0\n", .{source_text.len});
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = page_index, .data = index_line });
    const title_index = try std.fs.path.join(h.a, &.{ root, @import("wikimedia_dump").page_title_index_filename });
    try @import("wikimedia_dump").buildPageTitleIndex(h.io, h.a, page_index, title_index);

    const output = try std.fs.path.join(h.a, &.{ dir, "failure-dictionary" });
    _ = try h.run(&.{ blob_builder, dump, output, "--expander-root", root, "--workers", "1" }, 0);
    _ = try h.run(&.{ verifier, output }, 0);
    const report_path = try std.fs.path.join(h.a, &.{ output, "fallback-pages.jsonl" });
    const report = try std.Io.Dir.cwd().readFileAlloc(h.io, report_path, h.a, .unlimited);
    var parsed = try std.json.parseFromSlice(std.json.Value, h.a, std.mem.trim(u8, report, " \t\r\n"), .{});
    defer parsed.deinit();
    const reasons = parsed.value.object.get("reasons") orelse return error.InvalidFallbackReport;
    try h.require(reasons == .array and reasons.array.items.len == 2, "operational fallback report contains generic and precise reasons");
    try h.require(std.mem.eql(u8, reasons.array.items[0].string, "expansion_error"), "operational fallback report names expansion category");
    try h.require(std.mem.eql(u8, reasons.array.items[1].string, "expansion_error:expand:E"), "operational fallback report preserves worker stage and error name");
    const text = try h.run(&.{ bin, "lookup", "failure-page", "--root", output, "--language", "Unclassified", "--details" }, 0);
    try h.require(std.mem.indexOf(u8, text, "Script error") == null and std.mem.indexOf(u8, text, "source that must not become synthetic") == null, "operational fallback publishes no invented or original body text");
    const inventory = try h.run(&.{ bin, "languages", "--root", output, "--format", "json" }, 0);
    var inventory_json = try std.json.parseFromSlice(std.json.Value, h.a, inventory, .{});
    defer inventory_json.deinit();
    const catalogue = inventory_json.value.object;
    const owners = catalogue.get("accounting").?.array.items;
    try h.require(catalogue.get("heading_count").?.integer == 1 and catalogue.get("language_count").?.integer == 0 and
        catalogue.get("unverified_count").?.integer == 1 and owners.len == 1 and
        std.mem.eql(u8, owners[0].object.get("heading").?.string, "Unclassified") and
        owners[0].object.get("code").?.string.len == 0 and owners[0].object.get("records").?.integer == 1,
        "failed expansion has only an unclassified owner and never an invented English owner");
    const exported = try h.run(&.{ bin, "export", "failure-page", "--root", output, "--language", "Unclassified" }, 0);
    var exported_json = try std.json.parseFromSlice(std.json.Value, h.a, exported, .{});
    defer exported_json.deinit();
    const entries = exported_json.value.object.get("entries").?.array.items;
    if (entries.len != 1) return error.InvalidFallbackExport;
    const entry_json = try std.json.Stringify.valueAlloc(h.a, entries[0], .{});
    var entry = try std.json.parseFromSlice(encoder.presentation_types.Entry, h.a, entry_json, .{});
    defer entry.deinit();
    try h.require(std.mem.eql(u8, entry.value.title, "failure-page") and entry.value.language != null and
        std.mem.eql(u8, entry.value.language.?, "Unclassified") and entry.value.language_code.len == 0 and
        entry.value.sections.len == 0 and entry.value.preamble_spans.len == 0 and
        entry.value.organization.lexemes.len == 0 and entry.value.references.len == 0 and entry.value.media.len == 0,
        "failed expansion retains its exact title and empty semantic body with no invented language code");

    for ([_][]const u8{ "assets", "request", "install", "unknown" }) |stage| {
        try writeFailureExpander(h, script, stage, "E", "d", true);
        const failed_output = try std.fmt.allocPrint(h.a, "{s}/infrastructure-{s}", .{ dir, stage });
        _ = try h.run(&.{ blob_builder, dump, failed_output, "--expander-root", root, "--workers", "1" }, 1);
        try h.require(!exists(h.io, try std.fs.path.join(h.a, &.{ failed_output, "page-coverage.json" })), "infrastructure failures cannot publish coverage");
    }

    // Missing capture is not the captured upstream M or V-empty state. Preserve
    // its framed error and stop before Writer can publish an empty fallback.
    const missing_name = "InterfaceMessageSnapshotMissing";
    const missing_detail = "original missing snapshot detail";
    try writeFailureExpander(h, script, "expand", missing_name, missing_detail, false);
    var missing_worker = expander.Worker.init(h.io, root, script, dump);
    defer missing_worker.deinit();
    try std.testing.expectError(error.InterfaceMessageSnapshotMissing, missing_worker.expand(h.a, 0, transport_probe_identity, "probe", source_text));
    try h.require(missing_worker.child == null and missing_worker.generation == 1 and missing_worker.oom_retry_attempts == 0, "missing interface input is reaped without OOM replay");
    try std.testing.expectEqualStrings(missing_name, missing_worker.last_failure.?.error_name);
    try std.testing.expectEqualStrings(missing_detail, missing_worker.last_failure.?.detail);
    const missing_output = try std.fs.path.join(h.a, &.{ dir, "missing-input-dictionary" });
    const missing_receipt = try std.fs.path.join(h.a, &.{ dir, "missing-input.json" });
    const invocation_id = "0123456789abcdef0123456789abcdef";
    const missing_args = [_][]const u8{ dump, missing_output, "--expander-root", root, "--workers", "1", "--failure-receipt", missing_receipt, "--invocation-id", invocation_id };
    const missing_command = try std.mem.concat(h.a, []const u8, &.{ &.{blob_builder}, &missing_args });
    _ = try h.run(missing_command, 1);
    for ([_][]const u8{ "page-coverage.json", "namespace-coverage.json", "complete.json" }) |marker|
        try h.require(!exists(h.io, try std.fs.path.join(h.a, &.{ missing_output, marker })), "missing interface input cannot publish completion");
    const missing_report = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ missing_output, "fallback-pages.jsonl" }), h.a, .limited(1024));
    try std.testing.expectEqual(@as(usize, 0), missing_report.len);
    const receipt_bytes = try std.Io.Dir.cwd().readFileAlloc(h.io, missing_receipt, h.a, .limited(64 * 1024));
    const missing_parsed = try std.json.parseFromSlice(std.json.Value, h.a, receipt_bytes, .{});
    defer missing_parsed.deinit();
    const receipt_row = missing_parsed.value.object;
    try std.testing.expectEqualStrings("wikidict.blob-build.failure.v1", receipt_row.get("schema").?.string);
    try std.testing.expectEqualStrings(missing_name, receipt_row.get("error_name").?.string);
    try std.testing.expectEqualStrings("deterministic-build-input", receipt_row.get("failure_class").?.string);
    try std.testing.expectEqualStrings(invocation_id, receipt_row.get("invocation_id").?.string);
    const saved_args = receipt_row.get("invocation_args").?.array.items;
    try std.testing.expectEqual(missing_args.len, saved_args.len);
    for (missing_args, saved_args) |expected, actual| try std.testing.expectEqualStrings(expected, actual.string);
    const missing_page = receipt_row.get("page").?.object;
    try std.testing.expectEqual(@as(i64, 0), missing_page.get("ordinal").?.integer);
    try std.testing.expectEqual(@as(i64, 0), missing_page.get("namespace").?.integer);
    try std.testing.expectEqualStrings("failure-page", missing_page.get("title").?.string);
    try std.testing.expectEqual(@as(i64, 1), missing_page.get("page_id").?.integer);
    try std.testing.expectEqual(@as(i64, 1), missing_page.get("revision_id").?.integer);
    const missing_source = receipt_row.get("source").?.object;
    try std.testing.expectEqual(@as(i64, @intCast(source_text.len)), missing_source.get("bytes").?.integer);
    var source_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source_text, &source_hash, .{});
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(source_hash, .lower), missing_source.get("sha256").?.string);
    const missing_remote = receipt_row.get("worker").?.object;
    try std.testing.expectEqualStrings("expand", missing_remote.get("stage").?.string);
    try std.testing.expectEqualStrings(missing_name, missing_remote.get("error_name").?.string);
    try std.testing.expectEqualStrings(missing_detail, missing_remote.get("detail").?.string);

    // Real framed worker response, rather than a local allocator failure.
    // Rewriting the existing executable preserves its mode, as the old literal fixture did.
    try writeFailureExpander(h, script, "expand", "OutOfMemory", "", false);
    var exhausted = expander.Worker.init(h.io, root, script, dump);
    defer exhausted.deinit();
    try std.testing.expectError(error.OutOfMemory, exhausted.expand(h.a, 0, transport_probe_identity, "probe", source_text));
    try h.require(exhausted.child == null, "exhausted worker is retired");
    try h.require(std.mem.eql(u8, exhausted.last_failure.?.error_name, "OutOfMemory"), "remote OOM retains diagnostics");
    const oom_output = try std.fs.path.join(h.a, &.{ dir, "oom-dictionary" });
    _ = try h.run(&.{ blob_builder, dump, oom_output, "--expander-root", root, "--workers", "1" }, 1);
    try h.require(!exists(h.io, try std.fs.path.join(h.a, &.{ oom_output, "page-coverage.json" })), "remote OOM cannot publish successful coverage");
    const oom_shards = try std.fs.path.join(h.a, &.{ dir, "oom-shards" });
    _ = try h.run(&.{ blob_builder, dump, oom_shards, "--expander-root", root, "--workers", "1", "--shard-pages", "1", "--limit-pages", "1", "--index-byte-offset", "0" }, 1);
    try h.require(!exists(h.io, try std.fs.path.join(h.a, &.{ oom_shards, "00000000" })), "remote OOM cannot publish a continuous shard");

    try coldRetryProbe(h, blob_builder, verifier, root, dump, dir);

    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = script, .data =
        \\#!/usr/bin/env python3
        \\import struct, sys, time
        \\def exact(n):
        \\    out=bytearray()
        \\    while len(out)<n:
        \\        part=sys.stdin.buffer.read(n-len(out))
        \\        if not part:raise EOFError('incomplete fixture request')
        \\        out.extend(part)
        \\    return bytes(out)
        \\head=exact(4)
        \\size=struct.unpack('<I',head)[0]
        \\assert 0<size<=32*1024*1024
        \\request=exact(size)
        \\assert request and request[0]==5
        \\sys.stdout.buffer.write(struct.pack('<I',10)+b'\x85\x03');sys.stdout.buffer.flush()
        \\sys.stdout.buffer.write(struct.pack('<Q',time.process_time_ns()));sys.stdout.buffer.flush()
        \\while True:pass
        \\
    });
    const timed_out = try std.fs.path.join(h.a, &.{ dir, "timeout-dictionary" });
    try h.requireTimeout(&.{ blob_builder, dump, timed_out, "--expander-root", root, "--workers", "1", "--expansion-timeout-ms", "100" });
    try h.require(!exists(h.io, try std.fs.path.join(h.a, &.{ timed_out, "page-coverage.json" })), "timed-out build cannot publish successful coverage");
    const timed_shards = try std.fs.path.join(h.a, &.{ dir, "timeout-shards" });
    try h.requireTimeout(&.{ blob_builder, dump, timed_shards, "--expander-root", root, "--workers", "1", "--shard-pages", "1", "--limit-pages", "1", "--index-byte-offset", "0", "--expansion-timeout-ms", "100" });
    try h.require(!exists(h.io, try std.fs.path.join(h.a, &.{ timed_shards, "00000000" })), "timed-out continuous shard cannot publish");
}

fn writeProbeManifest(h: *Harness, root: []const u8, manifest: []const u8) !void {
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(h.a);
    for ([_][]const u8{ "Root", "Dependency", "Unused" }, [_][]const u8{ "root.lua", "dependency.lua", "unused.lua" }, 1..) |name, path, id| {
        const file = try std.fs.path.join(h.a, &.{ root, path });
        const stat = try std.Io.Dir.cwd().statFile(h.io, file, .{});
        const title = try std.fmt.allocPrint(h.a, "Module:{s}", .{name});
        const row = try std.json.Stringify.valueAlloc(h.a, .{ .page_id = id, .title = title, .path = path, .bytes = stat.size }, .{});
        try rows.appendSlice(h.a, row);
        try rows.append(h.a, '\n');
    }
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = manifest, .data = rows.items });
}

fn compilerPipelineProbe(h: *Harness, compiler: []const u8, leaf_bc: []const u8, dir: []const u8) !void {
    const root = try std.fs.path.join(h.a, &.{ dir, "compiler-probe" });
    try std.Io.Dir.cwd().createDirPath(h.io, root);
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = try std.fs.path.join(h.a, &.{ root, "namespace-registry.tsv" }), .data = @import("namespace_registry").english_test_fixture });
    const manifest = try std.fs.path.join(h.a, &.{ root, "manifest.jsonl" });
    const usage_path = try std.fs.path.join(h.a, &.{ root, "lua-usage.tsv" });
    const unused = try std.fs.path.join(h.a, &.{ root, "unused.lua" });
    const root_source = try std.fs.path.join(h.a, &.{ root, "root.lua" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = root_source, .data = "local d = require('Module:Alias'); return {run=function() return d end}" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = try std.fs.path.join(h.a, &.{ root, "dependency.lua" }), .data = "return {run=function() return require('Module:Root') end}" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = try std.fs.path.join(h.a, &.{ root, "module-redirects.tsv" }), .data = "M\tModule:Alias\tModule:Dependency\n" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = usage_path, .data = "P\tModule:Root\t1\n" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = unused, .data = "this is deliberately invalid Lua !!!" });
    try writeProbeManifest(h, root, manifest);
    const serial = try std.fs.path.join(h.a, &.{ root, "serial" });
    const parallel = try std.fs.path.join(h.a, &.{ root, "parallel" });
    _ = try h.run(&.{ compiler, manifest, root, serial, "--parse-workers", "1", "--value-leaf-bc", leaf_bc }, 0);
    _ = try h.run(&.{ compiler, manifest, root, parallel, "--parse-workers", "4", "--value-leaf-bc", leaf_bc }, 0);
    const plan = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ serial, "compile-plan.tsv" }), h.a, .unlimited);
    const parallel_plan = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ parallel, "compile-plan.tsv" }), h.a, .unlimited);
    try h.require(std.mem.eql(u8, plan, parallel_plan), "parallel parsing preserves deterministic plans through redirects and cycles");
    try h.require(std.mem.count(u8, plan, "\n") == 4, "unreachable invalid Lua is never parsed");
    const serial_metadata = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ serial, "program.meta" }), h.a, .unlimited);
    const parallel_metadata = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ parallel, "program.meta" }), h.a, .unlimited);
    try h.require(std.mem.eql(u8, serial_metadata, parallel_metadata), "parallel parsing preserves emitted program metadata");
    // Both dynamic signals must widen to include the invalid module. Syntax
    // diagnostics are deferred to require, exercised by loadDataCacheProbe below;
    // analysis must still finish and join every parser worker within its deadline.
    for (0..2) |mode| {
        try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = usage_path, .data = if (mode == 0) "D\tmodule\n" else "P\tModule:Root\t1\n" });
        if (mode == 1) try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = root_source, .data = "return {run=function(name) return require(name) end}" });
        if (mode == 1) try writeProbeManifest(h, root, manifest);
        const analyzed = try std.process.run(h.a, h.io, .{
            .argv = &.{ compiler, manifest, root, parallel, "--analysis-only", "--parse-workers", "4" },
            .stdout_limit = .limited(16 * 1024 * 1024),
            .stderr_limit = .limited(4 * 1024 * 1024),
            .timeout = (std.Io.Timeout{ .duration = .{ .raw = .fromSeconds(180), .clock = .awake } }).toDeadline(h.io),
        });
        if (analyzed.term != .exited or analyzed.term.exited != 0) {
            std.debug.print("dynamic analysis child failed: {any}\n{s}\n{s}\n", .{ analyzed.term, analyzed.stdout, analyzed.stderr });
            return error.ChildFailed;
        }
        try h.require(std.mem.indexOf(u8, analyzed.stderr, "LLVM_PARSE selected=3/3 workers=4\n") != null and
            std.mem.indexOf(u8, analyzed.stderr, "LLVM_ANALYSIS_ONLY_DONE modules=3\n") != null,
            "both dynamic signals select every module and finish parallel analysis with deferred syntax diagnostics");
        h.checks += 1;
    }
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = unused, .data = "return {ok=true}" });
    try writeProbeManifest(h, root, manifest);
    _ = try h.run(&.{ compiler, manifest, root, parallel, "--analysis-only", "--parse-workers", "4" }, 0);
}

fn verifyFixture(h: *Harness, verifier: []const u8, root: []const u8, expected_error: ?[]const u8) ![]const u8 {
    const result = try std.process.run(h.a, h.io, .{
        .argv = &.{ verifier, root },
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = (std.Io.Timeout{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } }).toDeadline(h.io),
    });
    const expected_exit: u8 = if (expected_error != null) 1 else 0;
    if (result.term != .exited or result.term.exited != expected_exit) {
        std.debug.print("blob verifier fixture failed: {any}, expected {d}\n{s}\n{s}\n", .{ result.term, expected_exit, result.stdout, result.stderr });
        return error.ChildFailed;
    }
    if (expected_error) |name| try h.require(std.mem.indexOf(u8, result.stderr, name) != null, name);
    h.checks += 1;
    return result.stderr;
}

fn unclassifiedLanguageProbe(h: *Harness, pipeline: []const u8, verifier: []const u8, bin: []const u8, dir: []const u8) !void {
    const format = encoder.blob_format;
    const catalog = encoder.blob_catalog;
    const root = try std.fs.path.join(h.a, &.{ dir, "unclassified-dictionary" });
    const dump = try std.fs.path.join(h.a, &.{ dir, "unclassified.xml" });
    const namespaces = try std.fs.path.join(h.a, &.{ dir, "unclassified-namespaces.tsv" });
    const languages = try std.fs.path.join(h.a, &.{ dir, "unclassified-languages.tsv" });
    const magic = try std.fs.path.join(h.a, &.{ dir, "unclassified-magic-words.tsv" });
    try std.Io.Dir.cwd().writeFile(h.io, .{
        .sub_path = namespaces,
        .data = "# wikidict-namespace-registry-v1\n# wiki\tarwiktionary\n# dump-date\t20261001\n# content-language\tar\n" ++
            "0\t\t\tfirst-letter\t0\t1\t0\twikitext\tmain\tentries\n" ++
            "10\tقالب\tTemplate\tcase-sensitive\t1\t0\t0\twikitext\tcompile_only\ttemplates\n" ++
            "14\tتصنيف\tCategory\tfirst-letter\t1\t0\t0\twikitext\tcompile_only\tcategories\n" ++
            "828\tوحدة\tModule\tcase-sensitive\t1\t0\t0\tScribunto\tcompile_only\tmodules\n",
    });
    try std.Io.Dir.cwd().writeFile(h.io, .{
        .sub_path = languages,
        .data = "# wikidict-language-registry-v2\n# content-language\tar\n# mediawiki\nar\tالعربية\tar\tArabic\tara\n# iso-639-3\n",
    });
    try std.Io.Dir.cwd().writeFile(h.io, .{
        .sub_path = magic,
        .data = "# wikidict-magic-words-v2\n# wiki\tarwiktionary\n# dump-date\t20261001\n# content-language\tar\n" ++
            "invoke\t0\tاستدعاء\ninvoke\t0\tinvoke\nif\t0\tلو\nif\t0\tif\n" ++
            "ns\t0\tنط:\nns\t0\tNS:\nuc\t0\tكبير:\nuc\t0\tUC:\n" ++
            "displaytitle\t1\tDISPLAYTITLE\ndisplaytitle\t1\tعرض_العنوان\n" ++
            "defaultsort\t1\tDEFAULTSORT:\ndefaultsort\t1\tترتيب_افتراضي:\n",
    });
    try writePages(h.io, h.a, dump, &.{
        .{ .title = "mixed", .ns = 0, .id = 1, .body = "{{DISPLAYTITLE:''mixed''}}{{ترتيب_افتراضي:sort-key}}\n==العربية==\n# Known Arabic definition.\n" ++
            "# Localized parser: {{localized-wrapper|passed}}\n" ++
            "# Namespace and case aliases: {{نط:10}} / {{كبير:abc}}\n" ++
            "# Sensitive misses: {{displaytitle:wrong}} / {{defaultsort:wrong}}\n" ++
            "=={{اللغة|Fixture unknown language}}==\n===Noun===\n# Isolated unknown definition.\n" },
        .{ .title = "unknown-only", .ns = 0, .id = 2, .body = "=={{اللغة|Fixture unknown language}}==\n# Second isolated definition.\n" },
        .{ .title = "قالب:اللغة", .ns = 10, .id = 3, .body = "{{{1|}}}" },
        .{ .title = "قالب:localized-wrapper", .ns = 10, .id = 4, .body = "{{#لو:{{{1|}}}|{{#استدعاء:AliasProbe|run|{{{1|}}}}}|{{unselected-loop}}}}" },
        .{ .title = "قالب:unselected-loop", .ns = 10, .id = 5, .body = "{{unselected-loop}}" },
        .{ .title = "قالب:displaytitle:wrong", .ns = 10, .id = 6, .body = "ordinary displaytitle template" },
        .{ .title = "قالب:defaultsort:wrong", .ns = 10, .id = 7, .body = "ordinary defaultsort template" },
        .{ .title = "وحدة:AliasProbe", .ns = 828, .id = 8, .body = "return {run=function(frame) " ++
            "assert(frame.args[1] == 'passed'); " ++
            "local nested = frame:callParserFunction{name='#استدعاء',args={'AliasTarget','run',x='native'}}; " ++
            "assert(nested == 'nested-native'); " ++
            "return 'localized native ' .. frame.args[1] .. '; ' .. nested end}" },
        .{ .title = "وحدة:AliasTarget", .ns = 828, .id = 9, .body = "return {run=function(frame) return 'nested-' .. frame.args.x end}" },
    });
    _ = try h.run(&.{ pipeline, dump, root, "--namespace-registry-snapshot", namespaces, "--language-registry-snapshot", languages, "--magic-words-snapshot", magic, "--llvm-workers", "1", "--page-workers", "1" }, 0);
    const verified = try verifyFixture(h, verifier, root, null);
    try h.require(std.mem.indexOf(u8, verified, "verified compiled blobs: language_blobs=2 language_records=3 ") != null, "language-kind totals include retained unclassified records");
    try h.require(std.mem.indexOf(u8, verified, "unverified language data: blobs=1 records=2\n") != null, "verifier separately reports unverified records");

    const inventory = try h.run(&.{ bin, "languages", "--root", root, "--format", "json" }, 0);
    var inventory_json = try std.json.parseFromSlice(std.json.Value, h.a, inventory, .{});
    defer inventory_json.deinit();
    const object = inventory_json.value.object;
    try h.require(object.get("heading_count").?.integer == 2 and object.get("language_count").?.integer == 1 and object.get("unverified_count").?.integer == 1, "reader distinguishes known languages from the unclassified bucket");
    var known_found = false;
    var unverified_found = false;
    for (object.get("accounting").?.array.items) |item| {
        const row = item.object;
        if (std.mem.eql(u8, row.get("heading").?.string, "Unclassified")) {
            unverified_found = true;
            try h.require(row.get("code").?.string.len == 0 and std.mem.eql(u8, row.get("classification").?.string, "unverified") and row.get("records").?.integer == 2, "reserved bucket keeps an empty code and unverified classification");
        } else {
            known_found = true;
            try h.require(std.mem.eql(u8, row.get("heading").?.string, "العربية") and std.mem.eql(u8, row.get("code").?.string, "ar") and std.mem.eql(u8, row.get("classification").?.string, "language") and row.get("records").?.integer == 1, "known Arabic language metadata remains verified");
        }
    }
    try h.require(known_found and unverified_found, "both language classifications are present");
    const known = try h.run(&.{ bin, "lookup", "mixed", "--root", root, "--language", "العربية", "--details" }, 0);
    try h.require(std.mem.indexOf(u8, known, "Known Arabic definition.") != null and std.mem.indexOf(u8, known, "Isolated unknown definition.") == null, "an unresolved explicit declaration never inherits the previous language");
    try h.require(std.mem.indexOf(u8, known, "Localized parser: localized native passed; nested-native") != null, "localized invoke works through a parameterized lazy template and the compiled Lua frame API");
    try h.require(std.mem.indexOf(u8, known, "Namespace and case aliases: قالب / ABC") != null, "localized no-hash parser aliases retain captured trailing-colon semantics");
    try h.require(std.mem.indexOf(u8, known, "Sensitive misses: ordinary displaytitle template / ordinary defaultsort template") != null, "sensitive alias misses do not fall through to case-insensitive English parser functions");
    const unknown = try h.run(&.{ bin, "lookup", "mixed", "--root", root, "--language", "Unclassified", "--details" }, 0);
    try h.require(std.mem.indexOf(u8, unknown, "Isolated unknown definition.") != null and std.mem.indexOf(u8, unknown, "Fixture unknown language") != null and std.mem.indexOf(u8, unknown, "Known Arabic definition.") == null, "unclassified lookup preserves the exact unknown heading and its own definition");

    const fallback_path = try std.fs.path.join(h.a, &.{ root, "fallback-pages.jsonl" });
    const fallback_bytes = try std.Io.Dir.cwd().readFileAlloc(h.io, fallback_path, h.a, .limited(4096));
    var lines = std.mem.tokenizeScalar(u8, fallback_bytes, '\n');
    var fallback_count: usize = 0;
    var mixed_reported = false;
    var only_reported = false;
    while (lines.next()) |line| {
        var parsed = try std.json.parseFromSlice(std.json.Value, h.a, line, .{});
        defer parsed.deinit();
        const row = parsed.value.object;
        const title = row.get("title").?.string;
        if (std.mem.eql(u8, title, "mixed")) mixed_reported = true else if (std.mem.eql(u8, title, "unknown-only")) only_reported = true else return error.UnexpectedFallback;
        const reasons = row.get("reasons").?.array.items;
        try h.require(row.get("namespace").?.integer == 0 and reasons.len == 1 and std.mem.eql(u8, reasons[0].string, "unresolved_language_heading"), "unclassified records retain their precise fallback diagnostic");
        fallback_count += 1;
    }
    try h.require(fallback_count == 2 and mixed_reported and only_reported, "every isolated page is reported without losing content");

    var filename: [catalog.language_blob_filename_len]u8 = undefined;
    const unclassified_path = try std.fs.path.join(h.a, &.{ root, catalog.language_directory, catalog.languageBlobFilename("Unclassified", &filename) });
    const complete = try std.Io.Dir.cwd().readFileAlloc(h.io, unclassified_path, h.a, .limited(1024 * 1024));
    const blob = try format.inspect(complete);
    var records = blob.iterator();
    const record = (try records.next()) orelse return error.MissingUnclassifiedRecord;
    const corrupted_payload = try h.a.dupe(u8, record.payload);
    corrupted_payload[0] ^= 0xff;
    const Rejection = struct { name: []const u8, heading: []const u8, catalog_heading: ?[]const u8 = null, corrupt: bool = false, expected: []const u8 };
    const rejections = [_]Rejection{
        .{ .name = "ordinary-empty-code", .heading = "English", .expected = "UnverifiedLanguage" },
        .{ .name = "lowercase-reserved-name", .heading = "unclassified", .expected = "UnverifiedLanguage" },
        .{ .name = "spaced-reserved-name", .heading = "Unclassified ", .expected = "UnverifiedLanguage" },
        .{ .name = "catalog-mismatch", .heading = "Unclassified", .catalog_heading = "English", .expected = "UnexpectedLanguageBlob" },
        .{ .name = "corrupt-unclassified-payload", .heading = "Unclassified", .corrupt = true, .expected = "InvalidPresentation" },
    };
    for (rejections) |rejection| {
        const rejected_root = try std.fs.path.join(h.a, &.{ dir, rejection.name });
        try std.Io.Dir.cwd().createDirPath(h.io, try std.fs.path.join(h.a, &.{ rejected_root, catalog.language_directory }));
        const heading = rejection.catalog_heading orelse rejection.heading;
        const manifest = try std.fmt.allocPrint(h.a, "{s}\n{s}\n", .{ catalog.manifest_header, heading });
        try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = try std.fs.path.join(h.a, &.{ rejected_root, catalog.manifest_filename }), .data = manifest });
        const metadata = try format.buildLanguageMetadataAlloc(h.a, "", rejection.heading);
        const bytes = try format.buildAlloc(h.a, .language, metadata, &.{.{ .title = record.title, .payload = if (rejection.corrupt) corrupted_payload else record.payload }});
        const path = try std.fs.path.join(h.a, &.{ rejected_root, catalog.language_directory, catalog.languageBlobFilename(heading, &filename) });
        try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = path, .data = bytes });
        _ = try verifyFixture(h, verifier, rejected_root, rejection.expected);
    }
    _ = try verifyFixture(h, verifier, root, null);
}

fn structuredWikibaseProbe(h: *Harness, pipeline: []const u8, verifier: []const u8, bin: []const u8, dir: []const u8) !void {
    const root = try std.fs.path.join(h.a, &.{ dir, "wikibase-dictionary" });
    const dump = try std.fs.path.join(h.a, &.{ dir, "wikibase.xml" });
    const namespaces = try std.fs.path.join(h.a, &.{ dir, "wikibase-namespaces.tsv" });
    const languages = try std.fs.path.join(h.a, &.{ dir, "wikibase-languages.tsv" });
    const entities = try std.fs.path.join(h.a, &.{ dir, "wikibase-entities.tsv" });
    const page_links = try std.fs.path.join(h.a, &.{ dir, "wikibase-page-links.tsv" });
    const terms = try std.fs.path.join(h.a, &.{ dir, "wikibase-entity-terms.tsv" });
    const fallbacks = try std.fs.path.join(h.a, &.{ dir, "wikibase-language-fallbacks.tsv" });
    const messages = try std.fs.path.join(h.a, &.{ dir, "wikibase-interface-messages.tsv" });
    const site_info = try std.fs.path.join(h.a, &.{ dir, "wikibase-siteinfo.raw.json" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = site_info, .data = "{\"query\":{\"general\":{\"wikiid\":\"arwiktionary\",\"lang\":\"ar\",\"server\":\"//ar.wiktionary.org\",\"script\":\"/w/index.php\",\"articlepath\":\"/wiki/$1\"}}}" });
    try std.Io.Dir.cwd().writeFile(h.io, .{
        .sub_path = namespaces,
        .data = "# wikidict-namespace-registry-v1\n# wiki\tarwiktionary\n# dump-date\t20261001\n# content-language\tar\n" ++
            "0\t\t\tcase-sensitive\t0\t1\t0\twikitext\tmain\tentries\n" ++
            "8\tميدياويكي\tMediaWiki\tfirst-letter\t1\t0\t0\twikitext\tcompile_only\tstandard_build_input\n" ++
            "10\tقالب\tTemplate\tcase-sensitive\t1\t0\t0\twikitext\tcompile_only\ttemplates\n" ++
            "14\tتصنيف\tCategory\tfirst-letter\t1\t0\t0\twikitext\tcompile_only\tcategories\n" ++
            "828\tوحدة\tModule\tcase-sensitive\t1\t0\t0\tScribunto\tcompile_only\tmodules\n",
    });
    try std.Io.Dir.cwd().writeFile(h.io, .{
        .sub_path = languages,
        .data = "# wikidict-language-registry-v2\n# content-language\tar\n# mediawiki\nar\tالعربية\tar\tArabic\tara\n# iso-639-3\n",
    });
    const entity_identity = "# wiki=arwiktionary\n# date=20261001\n# content-language=ar\n# repository=https://www.wikidata.org\n";
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = page_links, .data = "# wikidict-wikibase-page-links-v1\tpartial\n1\tQ200\n2\t-\n3\t-\n# end\t3\n" });
    const lexeme = "{\"id\":\"L100\",\"type\":\"lexeme\",\"schemaVersion\":2,\"language\":\"Q13955\",\"lexicalCategory\":\"Q24905\"," ++
        "\"lemmas\":{\"ar\":{\"language\":\"ar\",\"value\":\"كَتَبَ\"}}," ++
        "\"claims\":{\"P5920\":[{\"rank\":\"normal\",\"mainsnak\":{\"snaktype\":\"value\",\"property\":\"P5920\",\"datatype\":\"wikibase-lexeme\",\"datavalue\":{\"type\":\"wikibase-entityid\",\"value\":{\"entity-type\":\"lexeme\",\"id\":\"L101\"}}}}]," ++
        "\"P5186\":[{\"rank\":\"normal\",\"mainsnak\":{\"snaktype\":\"value\",\"property\":\"P5186\",\"datatype\":\"wikibase-item\",\"datavalue\":{\"type\":\"wikibase-entityid\",\"value\":{\"entity-type\":\"item\",\"numeric-id\":400,\"id\":\"Q400\"}}}}]," ++
        "\"P9295\":[{\"rank\":\"normal\",\"mainsnak\":{\"snaktype\":\"value\",\"property\":\"P9295\",\"datatype\":\"wikibase-item\",\"datavalue\":{\"type\":\"wikibase-entityid\",\"value\":{\"entity-type\":\"item\",\"numeric-id\":200,\"id\":\"Q200\"}}}," ++
        "\"qualifiers\":{\"P1\":[{\"snaktype\":\"somevalue\",\"property\":\"P1\",\"datatype\":\"string\"}]},\"qualifiers-order\":[\"P1\"]," ++
        "\"references\":[{\"hash\":\"fixture-reference\",\"snaks\":{\"P2\":[{\"snaktype\":\"novalue\",\"property\":\"P2\",\"datatype\":\"string\"}]},\"snaks-order\":[\"P2\"]}]}," ++
        "{\"rank\":\"deprecated\",\"mainsnak\":{\"snaktype\":\"value\",\"property\":\"P9295\",\"datatype\":\"wikibase-item\",\"datavalue\":{\"type\":\"wikibase-entityid\",\"value\":{\"entity-type\":\"item\",\"numeric-id\":202,\"id\":\"Q202\"}}}}," ++
        "{\"rank\":\"preferred\",\"mainsnak\":{\"snaktype\":\"value\",\"property\":\"P9295\",\"datatype\":\"wikibase-item\",\"datavalue\":{\"type\":\"wikibase-entityid\",\"value\":{\"entity-type\":\"item\",\"numeric-id\":201,\"id\":\"Q201\"}}}}]}," ++
        "\"forms\":[{\"id\":\"L100-F1\",\"grammaticalFeatures\":[\"Q1350145\",\"Q2\"],\"representations\":{\"ar\":{\"language\":\"ar\",\"value\":\"كَاتِب\"}},\"claims\":{}}]," ++
        "\"senses\":[{\"id\":\"L100-S1\",\"glosses\":{\"ar\":{\"language\":\"ar\",\"value\":\"دوّن\"}},\"claims\":{}}]}";
    const root_lexeme = "{\"id\":\"L101\",\"type\":\"lexeme\",\"schemaVersion\":2,\"language\":\"Q13955\",\"lexicalCategory\":\"Q20136634\",\"lemmas\":{\"ar\":{\"language\":\"ar\",\"value\":\"كتب\"}},\"claims\":{}}";
    const arabic_item = "{\"id\":\"Q200\",\"type\":\"item\",\"schemaVersion\":2," ++
        "\"labels\":{\"ar\":{\"language\":\"ar\",\"value\":\"متعد\"},\"en\":{\"language\":\"en\",\"value\":\"transitive\"}}," ++
        "\"descriptions\":{\"ar\":{\"language\":\"ar\",\"value\":\"وصف عربي\"}},\"aliases\":{\"ar\":[{\"language\":\"ar\",\"value\":\"اسم بديل\"}]}," ++
        "\"sitelinks\":{\"arwiktionary\":{\"site\":\"arwiktionary\",\"title\":\"متعد\",\"badges\":[]},\"enwiktionary\":{\"site\":\"enwiktionary\",\"title\":\"transitive\",\"badges\":[]}},\"claims\":{}}";
    const fallback_item = "{\"id\":\"Q201\",\"type\":\"item\",\"schemaVersion\":2,\"labels\":{\"en\":{\"language\":\"en\",\"value\":\"ambitransitive\"}},\"descriptions\":{\"en\":{\"language\":\"en\",\"value\":\"English description\"}},\"claims\":{}}";
    try std.Io.Dir.cwd().writeFile(h.io, .{
        .sub_path = entities,
        .data = "# wikidict-wikibase-entities-v1\n" ++ entity_identity ++ "# profile=complete-entities-v1\n" ++
            "L100\tE\tL100\t" ++ lexeme ++ "\nL101\tE\tL101\t" ++ root_lexeme ++
            "\nL102\tE\tL100\t" ++ lexeme ++ "\nL404\tM\t\t\nQ200\tE\tQ200\t" ++ arabic_item ++
            "\nQ201\tE\tQ201\t" ++ fallback_item ++
            "\nQ202\tE\tQ202\t{\"id\":\"Q202\",\"type\":\"item\",\"schemaVersion\":2,\"labels\":{\"en\":{\"language\":\"en\",\"value\":\"deprecated fixture\"}},\"claims\":{}}\n",
    });
    try std.Io.Dir.cwd().writeFile(h.io, .{
        .sub_path = terms,
        .data = "# wikidict-wikibase-entity-terms-v1\n" ++ entity_identity ++ "# profile=resolved-default-terms-v1\n" ++
            "L100\tE\tL100\t{\"label\":null,\"description\":null}\n" ++
            "L101\tE\tL101\t{\"label\":null,\"description\":null}\n" ++
            "L102\tE\tL100\t{\"label\":null,\"description\":null}\nL404\tM\t\t\n" ++
            "Q200\tE\tQ200\t{\"label\":{\"language\":\"ar\",\"value\":\"متعد\"},\"description\":{\"language\":\"ar\",\"value\":\"وصف عربي\"}}\n" ++
            "Q201\tE\tQ201\t{\"label\":{\"language\":\"en\",\"value\":\"ambitransitive\",\"source-language\":\"en\"},\"description\":{\"language\":\"en\",\"value\":\"English description\"}}\n",
    });
    try std.Io.Dir.cwd().writeFile(h.io, .{
        .sub_path = fallbacks,
        .data = "# wikidict-language-fallbacks-v1\n# wiki\tarwiktionary\n# dump-date\t20261001\n# content-language\tar\n# mode\tstrict\n" ++
            "ar\t\nen\t\nfr\tde\tit\n",
    });
    try std.Io.Dir.cwd().writeFile(h.io, .{
        .sub_path = messages,
        .data = "# wikidict-interface-messages-v1\n# wiki\tarwiktionary\n# dump-date\t20261001\n# content-language\tar\n" ++
            "ar\tcomma-separator\tV\t، \nar\tand\tV\tو\nar\tword-separator\tV\t \n" ++
            "ar\twikibase-client-data-bridge-bailout-suggestion-go-to-repo-button\tV\tعرض {{WBREPONAME}}\n" ++
            "ar\tfixture-message\tV\tعربي $1 / $2\n" ++
            "en\tfixture-message\tV\tEnglish $1 / $2\n" ++
            "ar\tfixture-escaped\tV\tfirst\\nsecond\\tpart\\\\end\n" ++
            "ar\tfixture-missing\tM\n",
    });
    const module =
        \\local function fails(fn, fragment)
        \\  local ok, err = pcall(fn)
        \\  assert(not ok, 'expected explicit failure')
        \\  if fragment then assert(string.find(tostring(err), fragment, 1, true), tostring(err)) end
        \\end
        \\local site_configuration = mw.loadData('وحدة:SiteServerConfiguration')
        \\assert(site_configuration.code == 'ar' and site_configuration.server == '//ar.wiktionary.org')
        \\local captured_page_item = mw.wikibase.getEntityIdForCurrentPage()
        \\return {run=function(frame)
        \\  local expected_page_item = frame.args[1] == 'first' and 'Q200' or nil
        \\  assert(captured_page_item == expected_page_item)
        \\  assert(mw.wikibase.getEntityIdForCurrentPage() == expected_page_item)
        \\  local current_entity, nil_entity = mw.wikibase.getEntity(), mw.wikibase.getEntity(nil)
        \\  if expected_page_item then
        \\    assert(current_entity.id == 'Q200' and nil_entity.id == 'Q200' and current_entity ~= nil_entity)
        \\  else
        \\    assert(current_entity == nil and nil_entity == nil)
        \\  end
        \\  assert(mw.site.server == '//ar.wiktionary.org' and rawget(mw.site, 'server') == mw.site.server)
        \\  local found_server = false
        \\  for key, value in pairs(mw.site) do if key == 'server' then found_server = value == '//ar.wiktionary.org' end end
        \\  assert(found_server)
        \\  local footer_title = 'علم النفس الرياضي'
        \\  local footer_encoded = mw.uri.encode(footer_title, 'WIKI')
        \\  for _, mode in ipairs({'action', 'veaction'}) do
        \\    local footer = tostring(mw.uri.fullUrl(footer_title, mode .. '=edit&section=0'))
        \\    assert(footer == '//ar.wiktionary.org/w/index.php?title=' .. footer_encoded .. '&' .. mode .. '=edit&section=0')
        \\  end
        \\  assert(tostring(mw.uri.fullUrl(footer_title)) == '//ar.wiktionary.org/wiki/' .. footer_encoded)
        \\  local entity = mw.wikibase.getEntity('L100')
        \\  assert(entity.id == 'L100' and entity.schemaVersion == 2 and entity.type == 'lexeme')
        \\  assert(entity.language == 'Q13955' and entity.lexicalCategory == 'Q24905')
        \\  assert(entity.lemmas.ar.value == 'كَتَبَ' and entity.lemmas.ar.language == 'ar')
        \\  assert(entity.forms[0] == nil and #entity.forms == 1)
        \\  local form = entity.forms[1]
        \\  assert(form.id == 'L100-F1' and form.grammaticalFeatures[1] == 'Q1350145' and form.grammaticalFeatures[2] == 'Q2')
        \\  assert(form.representations.ar.value == 'كَاتِب' and next(form.claims) == nil)
        \\  assert(entity.senses[1].id == 'L100-S1' and entity.senses[1].glosses.ar.value == 'دوّن')
        \\  assert(entity:getId() == 'L100' and entity:getLanguage() == 'Q13955' and entity:getLexicalCategory() == 'Q24905')
        \\  local sense_getter = entity[frame.args[2] or 'getSenses']
        \\  local senses1, senses2 = sense_getter(entity), entity:getSenses()
        \\  assert(senses1 ~= senses2 and senses1[1] == senses2[1] and senses1[1] == entity.senses[1])
        \\  local sense = senses1[1]
        \\  assert(sense:getId() == 'L100-S1')
        \\  local gloss, gloss_language = sense.getGloss(sense)
        \\  assert(gloss == 'دوّن' and gloss_language == 'ar' and sense:getGloss('en') == nil)
        \\  local glosses = sense:getGlosses()
        \\  glosses[1][1] = 'changed pair'
        \\  assert(sense:getGloss('ar') == 'دوّن')
        \\  assert(next(sense:getAllStatements('P5831')) == nil)
        \\  assert(mw.wikibase.getEntity('L100-S1'):getGloss() == 'دوّن')
        \\  assert(next(mw.wikibase.getAllStatements('L100-S1', 'P5831')) == nil)
        \\  assert(mw.wikibase.getEntity('L100-S999') == nil)
        \\  fails(function() mw.wikibase.getEntity('L999-S1') end, 'Wikibase entity snapshot missing entity=L999')
        \\  local forms1, forms2 = entity:getForms(), entity:getForms()
        \\  assert(forms1 ~= forms2 and forms1[1] == forms2[1] and forms1[1] == entity.forms[1])
        \\  assert(forms1[1]:getGrammaticalFeatures() == form.grammaticalFeatures)
        \\  local representation, representation_language = forms1[1]:getRepresentation()
        \\  assert(representation == 'كَاتِب' and representation_language == 'ar')
        \\  local representations = forms1[1]:getRepresentations()
        \\  representations[1][1] = 'changed representation pair'
        \\  assert(form:getRepresentation('ar') == 'كَاتِب')
        \\  assert(mw.wikibase.getEntity('L100-F1'):getRepresentation('ar') == 'كَاتِب')
        \\  local root_id = entity.claims.P5920[1].mainsnak.datavalue.value.id
        \\  assert(root_id == 'L101' and entity.claims.P5186[1].mainsnak.datavalue.value.id == 'Q400')
        \\  local root = mw.wikibase.getEntity(root_id)
        \\  local lemmas = root:getLemmas()
        \\  assert(lemmas[0] == nil and #lemmas == 1 and lemmas[1][1] == 'كتب' and lemmas[1][2] == 'ar')
        \\  lemmas[1][1] = 'changed pair'
        \\  assert(root:getLemmas()[1][1] == 'كتب' and root.lemmas.ar.value == 'كتب')
        \\  assert(mw.wikibase.getEntity('L102').id == 'L100')
        \\  assert(root:getId() == 'L101' and #root:getSenses() == 0 and #root:getForms() == 0)
        \\  local object_statements = entity:getAllStatements('P9295')
        \\  object_statements[1].mainsnak.datavalue.value.id = 'Q997'
        \\  object_statements[1].references[1].hash = 'changed local reference'
        \\  local object_again = entity:getAllStatements('P9295')
        \\  assert(object_again[1].mainsnak.datavalue.value.id == 'Q200')
        \\  assert(object_again[1].references[1].hash == 'fixture-reference')
        \\  fails(function() object_again[1].qualifiers.P1 = {} end)
        \\  local statements = mw.wikibase.getAllStatements('L100', 'P9295')
        \\  assert(statements[0] == nil and #statements == 3)
        \\  assert(statements[1].rank == 'normal' and statements[2].rank == 'deprecated' and statements[3].rank == 'preferred')
        \\  assert(statements[1].mainsnak.datavalue.value['numeric-id'] == 200)
        \\  assert(statements[1].qualifiers.P1[1].snaktype == 'somevalue')
        \\  assert(statements[1]['qualifiers-order'][1] == 'P1')
        \\  assert(statements[1].references[1].hash == 'fixture-reference' and statements[1].references[1].snaks.P2[1].snaktype == 'novalue')
        \\  fails(function() entity.claims.P9295 = {} end)
        \\  fails(function() statements[1].qualifiers.P1 = {} end)
        \\  fails(function() statements[1].references[1] = {} end)
        \\  local labels = {}
        \\  for _, statement in ipairs(statements) do
        \\    if statement.rank ~= 'deprecated' then
        \\      local label, language = mw.wikibase.getLabelWithLang(statement.mainsnak.datavalue.value.id)
        \\      table.insert(labels, label .. ':' .. language)
        \\    end
        \\  end
        \\  assert(table.concat(labels, ',') == 'متعد:ar,ambitransitive:en')
        \\  entity.lemmas.ar.value = 'changed lemma'
        \\  form.representations.ar.value = 'changed form'
        \\  entity.claims.P9295[1].mainsnak.datavalue.value.id = 'Q999'
        \\  assert(statements[1].mainsnak.datavalue.value.id == 'Q200')
        \\  statements[1].mainsnak.datavalue.value.id = 'Q998'
        \\  statements[2].rank = 'normal'
        \\  local fresh = mw.wikibase.getEntity('L100')
        \\  assert(fresh.lemmas.ar.value == 'كَتَبَ' and fresh.forms[1].representations.ar.value == 'كَاتِب')
        \\  assert(fresh.claims.P9295[1].mainsnak.datavalue.value.id == 'Q200')
        \\  local fresh_statements = mw.wikibase.getAllStatements('L100', 'P9295')
        \\  assert(fresh_statements[1].mainsnak.datavalue.value.id == 'Q200' and fresh_statements[2].rank == 'deprecated')
        \\  local absent_property = mw.wikibase.getAllStatements('L100', 'P999')
        \\  assert(next(absent_property) == nil)
        \\  absent_property[1] = 'local mutation'
        \\  assert(next(mw.wikibase.getAllStatements('L100', 'P999')) == nil)
        \\  local item = mw.wikibase.getEntity('Q200')
        \\  fails(function() item.labels.ar = {} end)
        \\  fails(function() item.descriptions.ar = {} end)
        \\  fails(function() item.aliases.ar = {} end)
        \\  fails(function() item.sitelinks.arwiktionary = {} end)
        \\  assert(item:getId() == 'Q200' and item:getSitelink() == 'متعد' and item:getSitelink('enwiktionary') == 'transitive')
        \\  assert(item:getSitelink('frwiktionary') == nil)
        \\  assert(mw.wikibase.getGlobalSiteId() == 'arwiktionary')
        \\  assert(mw.wikibase.getSitelink('Q200') == 'متعد')
        \\  assert(mw.wikibase.getSitelink('Q200', 'enwiktionary') == 'transitive')
        \\  assert(mw.wikibase.getSitelink('Q200', 'frwiktionary') == nil)
        \\  item.labels.ar.value = 'changed label'
        \\  item.sitelinks.arwiktionary.title = 'changed sitelink'
        \\  assert(item:getSitelink() == 'changed sitelink')
        \\  assert(mw.wikibase.getLabelByLang('Q200', 'ar') == 'متعد' and mw.wikibase.getSitelink('Q200') == 'متعد')
        \\  assert(mw.wikibase.getLabel('Q201') == 'ambitransitive')
        \\  assert(mw.wikibase.getLabelByLang('Q201', 'ar') == nil and mw.wikibase.getLabelByLang('Q201', 'en') == 'ambitransitive')
        \\  local fallback_item = mw.wikibase.getEntity('Q201')
        \\  assert(fallback_item.labels.ar.value == 'ambitransitive' and fallback_item.labels.ar.language == 'en')
        \\  assert(fallback_item.labels.ar['source-language'] == 'en' and fallback_item.descriptions.ar.value == 'English description')
        \\  assert(mw.wikibase.getLabelByLang('Q201', 'ar') == nil)
        \\  assert(mw.wikibase.getEntity('L404') == nil and next(mw.wikibase.getAllStatements('L404', 'P5920')) == nil)
        \\  local no_label, no_language = mw.wikibase.getLabelWithLang('L404')
        \\  assert(no_label == nil and no_language == nil)
        \\  fails(function() mw.wikibase.getEntity('L999') end, 'Wikibase entity snapshot missing entity=L999')
        \\  fails(function() mw.wikibase.getLabelWithLang('Q202') end, 'Wikibase entity-term snapshot missing entity=Q202')
        \\  assert(mw.wikibase.getEntity('L100').lemmas.ar.value == 'كَتَبَ')
        \\  local content = mw.language.getContentLanguage()
        \\  assert(content:getCode() == 'ar')
        \\  assert(#mw.language.getFallbacksFor('ar', mw.language.FALLBACK_STRICT) == 0)
        \\  assert(#mw.language.getFallbacksFor('en') == 0)
        \\  local chain = mw.language.getFallbacksFor('fr')
        \\  assert(table.concat(chain, ',') == 'de,it,en')
        \\  table.insert(chain, 1, 'fr')
        \\  chain[2] = 'changed fallback'
        \\  assert(table.concat(mw.language.getFallbacksFor('fr'), ',') == 'de,it,en')
        \\  assert(table.concat(mw.language.new('fr'):getFallbackLanguages(mw.language.FALLBACK_STRICT), ',') == 'de,it')
        \\  local object_chain = content:getFallbackLanguages()
        \\  assert(#object_chain == 1 and object_chain[1] == 'en')
        \\  table.insert(object_chain, 1, 'ar')
        \\  assert(table.concat(content:getFallbackLanguages(), ',') == 'en')
        \\  fails(function() mw.language.getFallbacksFor('es') end)
        \\  local comma = mw.message.new('Comma-separator'):plain()
        \\  local word_separator = mw.message.new('Word-separator')
        \\  assert(comma == '، ' and mw.message.new('And'):plain() == 'و')
        \\  assert(word_separator:plain() == ' ' and word_separator:exists() and not word_separator:isBlank())
        \\  assert(mw.message.new('fixture-message', 'value', 7):plain() == 'عربي value / 7')
        \\  assert(mw.message.new('fixture-message', 'value', 7):inLanguage('en'):plain() == 'English value / 7')
        \\  assert(mw.message.new('fixture-escaped'):plain() == 'first\nsecond\tpart\\end')
        \\  local missing_message = mw.message.new('fixture-missing')
        \\  assert(not missing_message:exists() and missing_message:plain() == '⧼fixture-missing⧽')
        \\  local edit = mw.message.new('Wikibase-client-data-bridge-bailout-suggestion-go-to-repo-button'):plain()
        \\  assert(edit == 'عرض {{WBREPONAME}}')
        \\  edit = string.gsub(edit, '{{WBREPONAME}}', 'ويكي بيانات')
        \\  return '<table><caption>Captured Wikibase ' .. frame.args[1] .. '</caption><tr><td>' ..
        \\    fresh.lemmas.ar.value .. comma .. root.lemmas.ar.value .. word_separator:plain() .. mw.message.new('And'):plain() ..
        \\    word_separator:plain() .. fresh.forms[1].representations.ar.value .. '</td></tr><tr><td>' ..
        \\    table.concat(labels, ',') .. '</td></tr><tr><td>' .. edit .. '</td></tr></table>'
        \\end, raise=function() error('intentional fixture Lua failure') end}
    ;
    try writePages(h.io, h.a, dump, &.{
        .{ .title = "entity-first", .ns = 0, .id = 1, .body = "==العربية==\n{{#invoke:EntityProbe|run|first}}\n# Suppressed error: {{#iferror:{{#invoke:EntityProbe|raise}}|recovered}}\n" },
        .{ .title = "entity-second", .ns = 0, .id = 2, .body = "==العربية==\n{{#invoke:EntityProbe|run|second}}\n" },
        .{ .title = "entity-visible-error", .ns = 0, .id = 3, .body = "==العربية==\n# Before visible error: {{#invoke:EntityProbe|raise}}; after visible error.\n" },
        .{ .title = "وحدة:EntityProbe", .ns = 828, .id = 4, .body = module },
        // Exact unconditional CS1/Configuration rev1097951 lines1419-1422.
        .{ .title = "وحدة:SiteServerConfiguration", .ns = 828, .id = 5, .body = "local lang_obj = mw.language.getContentLanguage()\n" ++
            "local this_wiki_code = lang_obj:getCode();\n" ++
            "if string.match (mw.site.server, 'wikidata') then\n" ++
            "  this_wiki_code = mw.getCurrentFrame():callParserFunction('int', {'lang'});\n" ++
            "end\nreturn {code=this_wiki_code, server=mw.site.server}" },
    });
    _ = try h.run(&.{
        pipeline,                         dump,                            root,
        "--namespace-registry-snapshot",  namespaces,                      "--language-registry-snapshot",
        languages,                        "--wikibase-entities-snapshot",  entities,
        "--wikibase-page-links-snapshot", page_links,                      "--wikibase-entity-terms-snapshot",
        terms,                            "--language-fallbacks-snapshot", fallbacks,
        "--interface-messages-snapshot",  messages,                        "--site-info-snapshot",
        site_info,                        "--llvm-workers",                "1",
        "--page-workers",                 "1",
    }, 0);
    _ = try verifyFixture(h, verifier, root, null);
    const cases = [_]struct { title: []const u8, caption: []const u8 }{
        .{ .title = "entity-first", .caption = "Captured Wikibase first" },
        .{ .title = "entity-second", .caption = "Captured Wikibase second" },
    };
    for (cases) |case| {
        const output = try h.run(&.{ bin, "lookup", case.title, "--root", root, "--language", "العربية", "--details" }, 0);
        try h.require(std.mem.indexOf(u8, output, case.caption) != null, "structured Wikibase assertions execute on each page through the native worker");
        try h.require(std.mem.indexOf(u8, output, "كَتَبَ، كتب و كَاتِب") != null, "full lexeme, root and form fields survive native compilation and presentation encoding");
        try h.require(std.mem.indexOf(u8, output, "متعد:ar,ambitransitive:en") != null, "statement order and actual resolved-label languages survive publication");
        try h.require(std.mem.indexOf(u8, output, "عرض ويكي بيانات") != null, "plain captured messages preserve placeholders until Lua replaces them");
        try h.require(std.mem.indexOf(u8, output, "Lua error") == null and std.mem.indexOf(u8, output, "#invoke") == null, "snapshot API failures are caught explicitly and never replace the successful fixture");
        if (std.mem.eql(u8, case.title, "entity-first"))
            try h.require(std.mem.indexOf(u8, output, "Suppressed error: recovered") != null, "iferror suppresses a source-raised Scribunto failure before presentation compilation");
    }
    const visible_error = try h.run(&.{ bin, "lookup", "entity-visible-error", "--root", root, "--language", "العربية", "--details" }, 0);
    try h.require(std.mem.indexOf(u8, visible_error, "Before visible error:") != null and
        std.mem.indexOf(u8, visible_error, "intentional fixture Lua failure") != null and
        std.mem.indexOf(u8, visible_error, "; after visible error.") != null, "a visible source-raised Lua error preserves the diagnostic text and surrounding definition");
    const fallback_bytes = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ root, "fallback-pages.jsonl" }), h.a, .limited(4096));
    var fallback_lines = std.mem.tokenizeScalar(u8, fallback_bytes, '\n');
    var fallback_count: usize = 0;
    while (fallback_lines.next()) |line| {
        var parsed = try std.json.parseFromSlice(std.json.Value, h.a, line, .{});
        defer parsed.deinit();
        const row = parsed.value.object;
        try h.require(std.mem.eql(u8, row.get("title").?.string, "entity-visible-error"), "successful entity pages and suppressed errors remain clean");
        const reasons = row.get("reasons").?.array.items;
        try h.require(row.get("namespace").?.integer == 0 and reasons.len == 1 and
            std.mem.eql(u8, reasons[0].string, "rendered_lua_error"), "a retained Scribunto error has an explicit build-time quality diagnostic");
        fallback_count += 1;
    }
    try h.require(fallback_count == 1, "the visible Lua error is counted once in fallback accounting");

    // Missing capture evidence is fatal to the bundle, even inside Lua pcall.
    const absent_dump = try std.fs.path.join(h.a, &.{ dir, "uncaptured.xml" });
    const absent_root = try std.fs.path.join(h.a, &.{ dir, "uncaptured" });
    try writePages(h.io, h.a, absent_dump, &.{
        .{ .title = "entity-first", .ns = 0, .id = 1, .body = "==العربية==\n{{#invoke:EntityProbe|run}}\n" },
        .{ .title = "وحدة:EntityProbe", .ns = 828, .id = 4, .body = "return {run=function() pcall(function() mw.message.new('fixture-uncaptured'):plain() end) return 'ignored' end}" },
    });
    const absent = try std.process.run(h.a, h.io, .{
        .argv = &.{ pipeline, absent_dump, absent_root, "--namespace-registry-snapshot", namespaces,
            "--language-registry-snapshot", languages, "--interface-messages-snapshot", messages,
            "--language-fallbacks-snapshot", fallbacks, "--llvm-workers", "1", "--page-workers", "1" },
        .stdout_limit = .limited(16 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
        .timeout = (std.Io.Timeout{ .duration = .{ .raw = .fromSeconds(180), .clock = .awake } }).toDeadline(h.io),
    });
    try h.require(absent.term == .exited and absent.term.exited != 0 and
        std.mem.indexOf(u8, absent.stderr, "InterfaceMessageSnapshotMissing") != null and
        std.mem.indexOf(u8, absent.stderr, "fixture-uncaptured") != null, "uncaptured messages abort bundling despite pcall");
}

fn hasSemanticLink(value: std.json.Value, target: []const u8, label: []const u8) bool {
    switch (value) {
        .object => |object| {
            if (object.get("target")) |destination| {
                if (object.get("text")) |text| {
                    if (destination == .string and text == .string and
                        std.mem.eql(u8, destination.string, target) and std.mem.eql(u8, text.string, label)) return true;
                }
            }
            for (object.values()) |child| {
                if (hasSemanticLink(child, target, label)) return true;
            }
        },
        .array => |array| for (array.items) |child| {
            if (hasSemanticLink(child, target, label)) return true;
        },
        else => {},
    }
    return false;
}

fn appendBoundarySemanticText(h: *Harness, value: std.json.Value, out: *std.ArrayList(u8)) !void {
    switch (value) {
        .object => |object| {
            if (object.get("kind")) |kind| if (kind == .string)
                try h.require(!std.mem.eql(u8, kind.string, "template"), "boundary literals publish without template instructions");
            if (object.get("text")) |text| if (text == .string) try out.appendSlice(h.a, text.string);
            for (object.values()) |child| try appendBoundarySemanticText(h, child, out);
        },
        .array => |array| for (array.items) |child| try appendBoundarySemanticText(h, child, out),
        else => {},
    }
}

fn hasBoundaryDiagnostic(value: std.json.Value) bool {
    switch (value) {
        .object => |object| {
            if (object.get("text")) |text| if (text == .string and std.mem.eql(u8, text.string, "[malformed template]")) {
                const kind = object.get("kind") orelse return false;
                const target = object.get("target") orelse return false;
                return kind == .string and std.mem.eql(u8, kind.string, "text") and target == .string and target.string.len == 0;
            };
            for (object.values()) |child| if (hasBoundaryDiagnostic(child)) return true;
        },
        .array => |array| for (array.items) |child| {
            if (hasBoundaryDiagnostic(child)) return true;
        },
        else => {},
    }
    return false;
}

fn preprocessingLiteralBoundaryProbe(h: *Harness, pipeline: []const u8, verifier: []const u8, bin: []const u8, dir: []const u8) !void {
    const dump = try std.fs.path.join(h.a, &.{ dir, "preprocessing-boundaries.xml" });
    const root = try std.fs.path.join(h.a, &.{ dir, "preprocessing-boundaries-dictionary" });
    const namespaces = try std.fs.path.join(h.a, &.{ dir, "preprocessing-boundaries-namespaces.tsv" });
    const languages = try std.fs.path.join(h.a, &.{ dir, "preprocessing-boundaries-languages.tsv" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = namespaces, .data = "# wikidict-namespace-registry-v1\n# wiki\tenwiktionary\n# dump-date\t20261001\n# content-language\ten\n" ++
        "0\t\t\tcase-sensitive\t0\t1\t0\twikitext\tmain\tentries\n" ++
        "10\tTemplate\tTemplate\tcase-sensitive\t1\t0\t0\twikitext\tcompile_only\ttemplates\n" ++
        "14\tCategory\tCategory\tcase-sensitive\t1\t0\t0\twikitext\tcompile_only\tcategories\n" ++
        "828\tModule\tModule\tcase-sensitive\t1\t0\t0\tScribunto\tcompile_only\tmodules\n" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = languages, .data = "# wikidict-language-registry-v2\n# content-language\ten\n# mediawiki\nen\tEnglish\ten\teng\n# iso-639-3\n" });
    const paired = "{{{missing|{<noinclude>x</noinclude>{uc:cat}}}}}";
    const commented = "{{{missing|{<!--x-->{uc:cat}}}}}";
    try writePages(h.io, h.a, dump, &.{
        .{ .title = "Boundary entry", .ns = 0, .id = 1, .body = "==English==\n# paired: {{BoundaryPaired}}\n# comment: {{BoundaryComment}}\n# direct: " ++ commented ++ "\n# length: {{#len:{{BoundaryPaired}}}}\n# lua: {{#invoke:BoundaryLua|run|{{BoundaryPaired}}}}\n# supplied: {{BoundaryPaired|missing=provided}}\n# action: {{BoundaryAction}}\n# protected: {{BoundaryProtected}}\n# included: {{BoundaryIncluded}}\n# selected: {{BoundarySelected}}\n# nested: {{BoundarySelectedNested}}\n# parser-name: {{#i<!--x-->f:x|yes|no}}\n# orphan: A<noinclude/>B }} {{uc:cat}} [[cat|after]]\n" },
        .{ .title = "Template:BoundaryPaired", .ns = 10, .id = 2, .body = paired },
        .{ .title = "Template:BoundaryComment", .ns = 10, .id = 3, .body = commented },
        .{ .title = "Template:BoundaryAction", .ns = 10, .id = 4, .body = paired ++ " [[cat|label]] {{uc:dog}} {{PAGENAME}}" },
        .{ .title = "Template:BoundaryProtected", .ns = 10, .id = 5, .body = "<nowiki>{<!--x-->{uc:cat}}</nowiki>" },
        .{ .title = "Module:BoundaryLua", .ns = 828, .id = 6, .body = "return {run=function(frame) assert(frame.args[1] == '{{uc:cat}}'); assert(#frame.args[1] == 10); return 'raw argument bytes verified' end}" },
        .{ .title = "Template:BoundaryIncluded", .ns = 10, .id = 7, .body = "{{{missing|{<includeonly></includeonly>{uc:cat}}}}}" },
        .{ .title = "Template:BoundarySelected", .ns = 10, .id = 8, .body = "<onlyinclude>{</onlyinclude><onlyinclude>{uc:cat}}</onlyinclude>" },
        .{ .title = "Template:BoundarySelectedNested", .ns = 10, .id = 9, .body = "<onlyinclude>{</onlyinclude><onlyinclude>{uc:{{uc:cat}}}}</onlyinclude>" },
    });
    _ = try h.run(&.{ pipeline, dump, root, "--namespace-registry-snapshot", namespaces, "--language-registry-snapshot", languages, "--llvm-workers", "1", "--page-workers", "1" }, 0);
    _ = try verifyFixture(h, verifier, root, null);
    const exported = try h.run(&.{ bin, "export", "Boundary entry", "--root", root, "--language", "English" }, 0);
    var parsed = try std.json.parseFromSlice(std.json.Value, h.a, exported, .{});
    defer parsed.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(h.a);
    try appendBoundarySemanticText(h, parsed.value, &text);
    for ([_][]const u8{ "paired: {{uc:cat}}", "comment: {{uc:cat}}", "direct: {{uc:cat}}", "length: 10", "lua: raw argument bytes verified", "supplied: provided}}", "action: {{uc:cat}} label DOG Boundary entry", "protected: {<!--x-->{uc:cat}}", "included: {{uc:cat}}", "selected: {{uc:cat}}", "nested: {{uc:CAT}}", "parser-name: yes", "orphan: AB [malformed template] CAT after" }) |expected|
        try h.require(std.mem.indexOf(u8, text.items, expected) != null, "real native expansion and Writer preserve exact literal defaults and independent actions");
    try h.require(hasSemanticLink(parsed.value, "cat", "label"), "default-boundary protection preserves the independent semantic link action");
    try h.require(std.mem.indexOf(u8, text.items, "<noinclude") == null and std.mem.indexOf(u8, text.items, "&#123;") == null, "published semantic text contains decoded literals and no preprocessing markers");
    const fallbacks = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ root, "fallback-pages.jsonl" }), h.a, .limited(4096));
    var fallback_row = try std.json.parseFromSlice(std.json.Value, h.a, std.mem.trim(u8, fallbacks, " \t\r\n"), .{});
    defer fallback_row.deinit();
    const reasons = fallback_row.value.object.get("reasons").?.array.items;
    try h.require(std.mem.eql(u8, fallback_row.value.object.get("title").?.string, "Boundary entry") and reasons.len == 1 and
        std.mem.eql(u8, reasons[0].string, "literal_markup"), "only the authored orphan closer adds a source diagnostic; literal defaults remain clean");
    try h.require(hasBoundaryDiagnostic(parsed.value), "orphan close publishes one nonaction text diagnostic while CAT and the independent link survive");
    for ([_][]const u8{"A<noinclude/>B [https:// broken link"}, 0..) |body, index| {
        const refused_dump = try std.fmt.allocPrint(h.a, "{s}/preprocessing-refused-{d}.xml", .{ dir, index });
        const refused_root = try std.fmt.allocPrint(h.a, "{s}/preprocessing-refused-{d}-dictionary", .{ dir, index });
        try writePages(h.io, h.a, refused_dump, &.{.{ .title = "Unrelated unresolved source", .ns = 0, .id = 1, .body = try std.fmt.allocPrint(h.a, "==English==\n# {s}\n", .{body}) }});
        const refused = try std.process.run(h.a, h.io, .{
            .argv = &.{ pipeline, refused_dump, refused_root, "--namespace-registry-snapshot", namespaces, "--language-registry-snapshot", languages, "--llvm-workers", "1", "--page-workers", "1" },
            .stdout_limit = .limited(4 * 1024 * 1024),
            .stderr_limit = .limited(4 * 1024 * 1024),
        });
        try h.require(refused.term == .exited and refused.term.exited == 1, "distant uncompiled source remains refused despite an unrelated inclusion boundary");
        try h.require(std.mem.indexOf(u8, refused.stderr, "UncompiledPresentation") != null or std.mem.indexOf(u8, refused.stderr, "UncompiledTemplate") != null, "negative control fails at the strict presentation guard");
    }
}

fn contentLanguageCaseProbe(h: *Harness, pipeline: []const u8, verifier: []const u8, bin: []const u8, dir: []const u8) !void {
    const case_module =
        \\return {run=function(frame)
        \\    local content = mw.getContentLanguage()
        \\    assert(content:getCode() == frame.args[1])
        \\    assert(content:uc('äbc') == 'ÄBC' and content:lc('ÄBC') == 'äbc')
        \\    assert(content:ucfirst('wǽre') == 'Wǽre' and content:lcfirst('WǽRE') == 'wǽRE')
        \\    assert(content:ucfirst('selfstandige naamwoorde') == 'Selfstandige naamwoorde')
        \\    assert(mw.ustring.upper('äbc') == 'ÄBC' and mw.ustring.lower('ÄBC') == 'äbc')
        \\    local af, ang = mw.language.new('af'), mw.language.new('ang')
        \\    assert(af:ucfirst('selfstandige naamwoorde') == 'Selfstandige naamwoorde')
        \\    assert(ang:lcfirst(ang:uc('da')) == 'dA' and ang:ucfirst('wǽre') == 'Wǽre')
        \\    local tr = mw.language.new('tr')
        \\    assert(tr:uc('istanbul') == 'ISTANBUL' and tr:lc('ISTANBUL') == 'istanbul')
        \\    assert(tr:ucfirst('istanbul') == 'İstanbul' and tr:ucfirst('ısparta') == 'Isparta')
        \\    assert(tr:lcfirst('Istanbul') == 'ıstanbul' and tr:lcfirst('İzmir') == 'izmir')
        \\    local az = mw.language.new('az')
        \\    assert(az:ucfirst('istanbul') == 'İstanbul' and az:lcfirst('Istanbul') == 'istanbul')
        \\    local kaa = mw.language.new('kaa')
        \\    assert(kaa:ucfirst('ıraq') == 'Íraq' and kaa:lcfirst('Íraq') == 'ıraq')
        \\    assert(mw.language.new('crh'):ucfirst('istanbul') == 'İstanbul')
        \\    assert(mw.language.new('az-latn'):ucfirst('istanbul') == 'Istanbul')
        \\    return 'content language ' .. content:getCode() .. ' case methods verified'
        \\end}
    ;
    const editions = [_]struct { code: []const u8, heading: []const u8, iso3: []const u8, template_ns: []const u8, title: []const u8 }{
        .{ .code = "af", .heading = "Afrikaans", .iso3 = "afr", .template_ns = "Sjabloon", .title = "koppelvlak" },
        .{ .code = "ang", .heading = "Englisc", .iso3 = "ang", .template_ns = "Bysen", .title = "fire" },
    };
    for (editions) |edition| {
        const prefix = try std.fmt.allocPrint(h.a, "{s}-content-case", .{edition.code});
        const root = try std.fs.path.join(h.a, &.{ dir, prefix });
        const dump = try std.fmt.allocPrint(h.a, "{s}/{s}.xml", .{ dir, prefix });
        const namespaces = try std.fmt.allocPrint(h.a, "{s}/{s}-namespaces.tsv", .{ dir, prefix });
        const languages = try std.fmt.allocPrint(h.a, "{s}/{s}-languages.tsv", .{ dir, prefix });
        try std.Io.Dir.cwd().writeFile(h.io, .{
            .sub_path = namespaces,
            .data = try std.fmt.allocPrint(h.a, "# wikidict-namespace-registry-v1\n# wiki\t{s}wiktionary\n# dump-date\t20261001\n# content-language\t{s}\n" ++
                "0\t\t\tcase-sensitive\t0\t1\t0\twikitext\tmain\tentries\n" ++
                "10\t{s}\tTemplate\tcase-sensitive\t1\t0\t0\twikitext\tcompile_only\ttemplates\n" ++
                "14\tCategory\tCategory\tcase-sensitive\t1\t0\t0\twikitext\tcompile_only\tcategories\n" ++
                "828\tModule\tModule\tcase-sensitive\t1\t0\t0\tScribunto\tcompile_only\tmodules\n", .{ edition.code, edition.code, edition.template_ns }),
        });
        try std.Io.Dir.cwd().writeFile(h.io, .{
            .sub_path = languages,
            .data = try std.fmt.allocPrint(h.a, "# wikidict-language-registry-v2\n# content-language\t{s}\n# mediawiki\n{s}\t{s}\t{s}\t{s}\n# iso-639-3\n", .{
                edition.code, edition.code, edition.heading, edition.code, edition.iso3,
            }),
        });
        if (std.mem.eql(u8, edition.code, "af")) {
            // Pinned koppelvlak -> Sjabloon:A, plus the paired first-case
            // operations used by Sjabloon:H. Keep the nested PAGENAME call.
            try writePages(h.io, h.a, dump, &.{
                .{ .title = "koppelvlak", .ns = 0, .id = 1, .body = "==Afrikaans==\n# {{A|Koppelvlak}}\n# {{H|selfstandige naamwoord}}\n# {{#invoke:CaseProbe|run|af}}\n" },
                .{ .title = "Sjabloon:A", .ns = 10, .id = 2, .body = "[[#Afrikaans (af)|{{ucfirst:{{PAGENAME}}}}]]" },
                .{ .title = "Sjabloon:H", .ns = 10, .id = 3, .body = "<includeonly>[[{{lcfirst:{{{1|}}}}}|{{ucfirst:{{{1|}}}}}]]</includeonly>" },
                .{ .title = "Module:CaseProbe", .ns = 828, .id = 4, .body = case_module },
            });
        } else {
            // Reduce the pinned cardinal -> context/tag and wikipedia
            // wrappers to their case expressions while preserving parameters.
            try writePages(h.io, h.a, dump, &.{
                .{ .title = "fire", .ns = 0, .id = 1, .body = "==Englisc==\n# Cardinal case: {{cardinal|lang=da}}\n# {{#invoke:CaseProbe|run|ang}}\n" },
                .{ .title = "Bysen:cardinal", .ns = 10, .id = 2, .body = "{{context/tag|cardinal|lang={{{lang}}}}}" },
                .{ .title = "Bysen:context/tag", .ns = 10, .id = 3, .body = "{{lcfirst:{{uc:{{{lang}}}}}}}" },
                .{ .title = "Module:CaseProbe", .ns = 828, .id = 4, .body = case_module },
                .{ .title = "wǽre", .ns = 0, .id = 5, .body = "==Englisc==\n# Wikipedia title: {{wikipedia}}\n" },
                .{ .title = "Bysen:wikipedia", .ns = 10, .id = 6, .body = "{{{1|{{ucfirst:{{PAGENAME}}}}}}}" },
            });
        }
        _ = try h.run(&.{ pipeline, dump, root, "--namespace-registry-snapshot", namespaces, "--language-registry-snapshot", languages, "--llvm-workers", "1", "--page-workers", "1" }, 0);
        _ = try verifyFixture(h, verifier, root, null);
        const word = try h.run(&.{ bin, "lookup", edition.title, "--root", root, "--language", edition.heading, "--details" }, 0);
        const witness = try std.fmt.allocPrint(h.a, "content language {s} case methods verified", .{edition.code});
        try h.require(std.mem.indexOf(u8, word, witness) != null, "native content-language and language-object case methods use inherited base rules and explicit first-character overrides");
        if (std.mem.eql(u8, edition.code, "af")) {
            const exported = try h.run(&.{ bin, "export", edition.title, "--root", root, "--language", edition.heading }, 0);
            var parsed = try std.json.parseFromSlice(std.json.Value, h.a, exported, .{});
            defer parsed.deinit();
            try h.require(hasSemanticLink(parsed.value, "#Afrikaans (af)", "Koppelvlak"), "Afrikaans A template preserves its fragment target and uppercases the nested current page name");
            try h.require(hasSemanticLink(parsed.value, "selfstandige naamwoord", "Selfstandige naamwoord"), "Afrikaans H template compiles both lower-first targets and upper-first link labels");
        } else {
            try h.require(std.mem.indexOf(u8, word, "Cardinal case: dA") != null, "Old English cardinal wrappers expand nested full uppercase and first lowercase calls");
            const wikipedia = try h.run(&.{ bin, "lookup", "wǽre", "--root", root, "--language", edition.heading, "--details" }, 0);
            try h.require(std.mem.indexOf(u8, wikipedia, "Wikipedia title: Wǽre") != null, "Old English default parameters preserve the current page title through ucfirst");
        }
        const fallbacks = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ root, "fallback-pages.jsonl" }), h.a, .limited(4096));
        try h.require(std.mem.trim(u8, fallbacks, " \t\r\n").len == 0, "Afrikaans and Old English case paths publish without expansion errors or visible Lua error fallbacks");
    }
}

fn loadDataCacheProbe(h: *Harness, pipeline: []const u8, verifier: []const u8, bin: []const u8, dir: []const u8) !void {
    // Exact retained ndswiktionary page14490/rev48608 source, copied unchanged
    // from its authenticated extraction manifest during candidate preparation.
    const invalid_nds = @embedFile("fixtures/nds-kardinaltalen.lua");
    const namespaces = try std.fs.path.join(h.a, &.{ dir, "load-data-namespaces.tsv" });
    const languages = try std.fs.path.join(h.a, &.{ dir, "load-data-languages.tsv" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = namespaces, .data = "# wikidict-namespace-registry-v1\n# wiki\tenwiktionary\n# dump-date\t20261001\n# content-language\ten\n" ++
        "0\t\t\tcase-sensitive\t0\t1\t0\twikitext\tmain\tentries\n" ++
        "10\tTemplate\tTemplate\tcase-sensitive\t1\t0\t0\twikitext\tcompile_only\ttemplates\n" ++
        "14\tCategory\tCategory\tcase-sensitive\t1\t0\t0\twikitext\tcompile_only\tcategories\n" ++
        "828\tModule\tModule\tcase-sensitive\t1\t0\t0\tScribunto\tcompile_only\tmodules\tModul\n" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = languages, .data = "# wikidict-language-registry-v2\n# content-language\ten\n# mediawiki\nen\tEnglish\ten\teng\n# iso-639-3\n" });
    const probe =
        \\local p = {}
        \\local namespaces = mw.site.namespaces
        \\local subjects = mw.site.subjectNamespaces
        \\local talks = mw.site.talkNamespaces
        \\local contents = mw.site.contentNamespaces
        \\function p.run()
        \\    assert(namespaces == mw.site.namespaces and subjects == mw.site.subjectNamespaces)
        \\    local bad = 'Modul:Kardinaltalen'
        \\    local function fails(loader)
        \\        local ok, message = pcall(loader, bad)
        \\        assert(not ok and type(message) == 'string')
        \\        assert(string.find(message, bad, 1, true) and string.find(message, 'UnexpectedToken', 1, true))
        \\    end
        \\    fails(require); fails(require)
        \\    fails(package.loaders[2])
        \\    package.loaded[bad] = false
        \\    fails(require)
        \\    assert(package.loaded[bad] == false)
        \\    package.loaded[bad] = nil
        \\    fails(require)
        \\    assert(package.loaded[bad] == nil)
        \\    fails(mw.loadData); fails(mw.loadData)
        \\    local caught, transformed = xpcall(function() return require(bad) end, function(message) return 'caught:' .. message end)
        \\    assert(not caught and string.find(transformed, 'caught:', 1, true) == 1)
        \\    package.loaded[bad] = 'syntax override'
        \\    assert(require(bad) == 'syntax override')
        \\    fails(package.loaders[2])
        \\    package.loaded[bad] = nil
        \\    fails(require)
        \\    local false_name = 'Module:Syntax False Cache Control'
        \\    package.loaded[false_name] = nil
        \\    package.loaded.__nds_false_loads = 0
        \\    assert(require(false_name) == false and require(false_name) == false)
        \\    assert(package.loaded.__nds_false_loads == 2)
        \\    package.loaded[false_name] = nil
        \\    assert(require(false_name) == false and package.loaded.__nds_false_loads == 3)
        \\    package.loaded[false_name] = false
        \\    assert(require(false_name) == false and package.loaded.__nds_false_loads == 4)
        \\    package.loaded[false_name] = 0
        \\    assert(require(false_name) == 0 and package.loaded.__nds_false_loads == 4)
        \\    package.loaded[false_name] = ''
        \\    assert(require(false_name) == '' and package.loaded.__nds_false_loads == 4)
        \\    local nil_name = 'Module:Syntax Nil Cache Control'
        \\    package.loaded[nil_name] = nil
        \\    package.loaded.__nds_nil_loads = 0
        \\    assert(require(nil_name) == true and require(nil_name) == true)
        \\    assert(package.loaded.__nds_nil_loads == 1)
        \\    package.loaded[nil_name] = false
        \\    assert(require(nil_name) == true and package.loaded.__nds_nil_loads == 2)
        \\    local explicit_false = 'Module:Syntax Explicit False Nil Control'
        \\    package.loaded[explicit_false] = nil
        \\    package.loaded.__nds_explicit_false_loads = 0
        \\    assert(require(explicit_false) == false and require(explicit_false) == false)
        \\    assert(package.loaded.__nds_explicit_false_loads == 2)
        \\    assert(talks == mw.site.talkNamespaces and contents == mw.site.contentNamespaces)
        \\    assert(namespaces ~= subjects and subjects ~= talks and talks ~= contents)
        \\    assert(namespaces[10] and namespaces[10] == namespaces.Template)
        \\    assert(subjects[10] == namespaces[10] and talks[10] == nil and contents[10] == nil)
        \\    assert(subjects.Template == nil and talks.Template == nil and contents.Template == nil)
        \\    local title = mw.title.getCurrentTitle().text
        \\    local a = mw.loadData('Module:headword/data')
        \\    local b = mw.loadData('Module:headword/data')
        \\    local expected = a.dynamic and title or 'STATIC'
        \\    assert(a.pagename == expected and b.pagename == expected)
        \\    assert(a.page.token == expected and b.page.token == expected)
        \\    assert(a.encoded_pagename == 'encoded:' .. expected)
        \\    assert(a.lemmas.nouns == true and b.lemmas.nouns == true)
        \\    local g = mw.loadData('Module:glossary/data')
        \\    local g2 = mw.loadData('Module:glossary/data')
        \\    assert(g.title == title and g2.title == title)
        \\    return 'data=' .. expected .. '; current=' .. title .. '; repeated loads preserved'
        \\end
        \\return p
    ;
    const static_data = "return {pagename='STATIC', encoded_pagename='encoded:STATIC', page={token='STATIC'}, lemmas={nouns=true}}";
    const page_data = "local title=mw.title.getCurrentTitle().text; return {dynamic=true, pagename=title, encoded_pagename='encoded:'..title, page={token=title}, lemmas={nouns=true}}";
    for ([_]bool{ false, true }) |dynamic| {
        const name = if (dynamic) "load-data-page" else "load-data-static";
        const dump = try std.fmt.allocPrint(h.a, "{s}/{s}.xml", .{ dir, name });
        const root = try std.fmt.allocPrint(h.a, "{s}/{s}-dictionary", .{ dir, name });
        // There is deliberately no Module:headword/page in either edition.
        try writePages(h.io, h.a, dump, &.{
            .{ .title = "Cache Alpha", .ns = 0, .id = 1, .body = "==English==\n# {{#invoke:LoadDataProbe|run}}\n# {{#invoke:IntegrationNativeEnvironment|run|17}} / {{#invoke:IntegrationNativeEnvironment|run|19}}\n" },
            .{ .title = "Cache Beta", .ns = 0, .id = 2, .body = "==English==\n# {{#invoke:LoadDataProbe|run}}\n# {{#invoke:IntegrationNativeEnvironment|run|31}} / {{#invoke:IntegrationNativeEnvironment|run|37}}\n" },
            .{ .title = "Cache Gamma", .ns = 0, .id = 3, .body = "==English==\n# {{#invoke:LoadDataProbe|run}}\n" },
            .{ .title = "Module:LoadDataProbe", .ns = 828, .id = 4, .body = probe },
            .{ .title = "Module:IntegrationNativeEnvironment", .ns = 828, .id = 7004, .body = invocation_native_probe_source },
            .{ .title = "Module:IntegrationNativeFieldCapture", .ns = 828, .id = 7005, .body = "local value = math.abs; return {value=value}" },
            .{ .title = "Module:IntegrationNativeMetatableCapture", .ns = 828, .id = 7006, .body = "local value = getmetatable(math); return {value=value}" },
            .{ .title = "Module:IntegrationPrivateEnvironmentData", .ns = 828, .id = 7007, .body = "integration_private_value = 'private child'; return {value=integration_private_value}" },
            .{ .title = "Module:IntegrationPristineFieldCapture", .ns = 828, .id = 7008, .body = "local value = math.abs; return {value=value}" },
            .{ .title = "Module:IntegrationPristineMetatableCapture", .ns = 828, .id = 7009, .body = "local value = getmetatable(math); return {value=value}" },
            .{ .title = "Module:IntegrationInvocationCapture", .ns = 828, .id = 7010, .body = "local value = integration_required_value; return {value=value}" },
            .{ .title = "Module:IntegrationInvocationConsumer", .ns = 828, .id = 7011, .body = "local capture = require('Module:IntegrationInvocationCapture'); return {value=capture.value}" },
            .{ .title = "Module:IntegrationExportDependency", .ns = 828, .id = 7012, .body = "return {child={x=7}}" },
            .{ .title = "Module:IntegrationExportHelper", .ns = 828, .id = 7013, .body = "return {read=function() local dependency=require('Module:IntegrationExportDependency'); return dependency.child.x end}" },
            .{ .title = "Module:IntegrationExportWarm", .ns = 828, .id = 7014, .body = "local helper=require('Module:IntegrationExportHelper'); local value=helper.read(); return {value=value}" },
            .{ .title = "Module:IntegrationExportCold", .ns = 828, .id = 7015, .body = "local helper=require('Module:IntegrationExportHelper'); local value=helper.read(); return {value=value}" },
            .{ .title = "Module:IntegrationDeclensionParent", .ns = 828, .id = 7016, .body = "export={parent_only=true}; local child=require('Module:IntegrationDeclensionChild'); assert(export==child and export.parent_only==nil); return export" },
            .{ .title = "Module:IntegrationDeclensionChild", .ns = 828, .id = 7017, .body = "export={child_only=true}; local nested=require('Module:IntegrationDeclensionNested'); assert(export==nested and export.child_only==nil); export['νίκη']=function() return integration_declension_value end; return export" },
            .{ .title = "Module:IntegrationDeclensionNested", .ns = 828, .id = 7018, .body = "export={}; export['γνώμη']=function() return integration_declension_value end; return export" },
            .{ .title = "Module:IntegrationDeclensionSibling", .ns = 828, .id = 7019, .body = "return {read=function() return export end}" },
            .{ .title = "Module:headword/data", .ns = 828, .id = 5, .body = if (dynamic) page_data else static_data },
            .{ .title = "Module:glossary/data", .ns = 828, .id = 6, .body = "return {title=mw.title.getCurrentTitle().text}" },
            .{ .title = "Modul:Kardinaltalen", .ns = 828, .id = 14490, .body = invalid_nds },
            .{ .title = "Module:Syntax False Cache Control", .ns = 828, .id = 14491, .body = "package.loaded.__nds_false_loads = (package.loaded.__nds_false_loads or 0) + 1; return false" },
            .{ .title = "Module:Syntax Nil Cache Control", .ns = 828, .id = 14492, .body = "package.loaded.__nds_nil_loads = (package.loaded.__nds_nil_loads or 0) + 1; return nil" },
            .{ .title = "Module:Syntax Explicit False Nil Control", .ns = 828, .id = 14493, .body = "package.loaded.__nds_explicit_false_loads = (package.loaded.__nds_explicit_false_loads or 0) + 1; package.loaded['Module:Syntax Explicit False Nil Control'] = false; return nil" },
            .{ .title = "Syntax Invoke", .ns = 0, .id = 7, .body = "==English==\n# {{#iferror:{{#invoke:Kardinaltalen|zahlenlinktabelle}}|SYNTAX INVOKE CAUGHT|BAD SYNTAX ACCEPTANCE}}\n" },
            .{ .title = "Syntax Independent", .ns = 0, .id = 8, .body = "==English==\n# INDEPENDENT CONTROL\n" },
        });
        _ = try h.run(&.{ pipeline, dump, root, "--namespace-registry-snapshot", namespaces, "--language-registry-snapshot", languages, "--llvm-workers", "1", "--page-workers", "1" }, 0);
        _ = try verifyFixture(h, verifier, root, null);
        for ([_][]const u8{ "Cache Alpha", "Cache Beta", "Cache Gamma" }) |title| {
            const word = try h.run(&.{ bin, "lookup", title, "--root", root, "--language", "English", "--details" }, 0);
            if (std.mem.eql(u8, title, "Cache Alpha"))
                try h.require(std.mem.indexOf(u8, word, "shared native environment:17 / shared native environment:19") != null, "same page opposite-value invokes retain modified native field and metatable initializer dependencies");
            if (std.mem.eql(u8, title, "Cache Beta"))
                try h.require(std.mem.indexOf(u8, word, "shared native environment:31 / shared native environment:37") != null, "another page retains exact native field/metatable values and private readonly loadData environment");
            const witness = try std.fmt.allocPrint(h.a, "data={s}; current={s}; repeated loads preserved", .{ if (dynamic) title else "STATIC", title });
            try h.require(std.mem.indexOf(u8, word, witness) != null and std.mem.indexOf(u8, word, "Lua error") == null, "compiled cold and warm loadData uses actual module results without invented dependencies or stale page fields");
        }
        const fallbacks = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ root, "fallback-pages.jsonl" }), h.a, .limited(4096));
        try h.require(std.mem.trim(u8, fallbacks, " \t\r\n").len == 0, "compiled static and page-sensitive data modules publish without fallback diagnostics");
        const invoked = try h.run(&.{ bin, "lookup", "Syntax Invoke", "--root", root, "--language", "English", "--details" }, 0);
        try h.require(std.mem.indexOf(u8, invoked, "SYNTAX INVOKE CAUGHT") != null and std.mem.indexOf(u8, invoked, "BAD SYNTAX ACCEPTANCE") == null, "actual compiler-generated syntax root fails at the existing invoke boundary");
        const independent = try h.run(&.{ bin, "lookup", "Syntax Independent", "--root", root, "--language", "English", "--details" }, 0);
        try h.require(std.mem.indexOf(u8, independent, "INDEPENDENT CONTROL") != null and std.mem.indexOf(u8, independent, "Lua error") == null, "retained invalid module does not prevent unrelated dictionary content");
    }
}

fn scriptCpuBudgetProbe(h: *Harness, pipeline: []const u8, verifier: []const u8, bin: []const u8, dir: []const u8) !void {
    const dump = try std.fs.path.join(h.a, &.{ dir, "script-cpu.xml" });
    const root = try std.fs.path.join(h.a, &.{ dir, "script-cpu-dictionary" });
    const namespaces = try std.fs.path.join(h.a, &.{ dir, "script-cpu-namespaces.tsv" });
    const languages = try std.fs.path.join(h.a, &.{ dir, "script-cpu-languages.tsv" });
    const messages = try std.fs.path.join(h.a, &.{ dir, "script-cpu-messages.tsv" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = namespaces, .data = "# wikidict-namespace-registry-v1\n# wiki\tenwiktionary\n# dump-date\t20261001\n# content-language\ten\n" ++
        "0\t\t\tcase-sensitive\t0\t1\t0\twikitext\tmain\tentries\n" ++
        "10\tTemplate\tTemplate\tcase-sensitive\t1\t0\t0\twikitext\tcompile_only\ttemplates\n" ++
        "14\tCategory\tCategory\tcase-sensitive\t1\t0\t0\twikitext\tcompile_only\tcategories\n" ++
        "828\tModule\tModule\tcase-sensitive\t1\t0\t0\tScribunto\tcompile_only\tmodules\n" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = languages, .data = "# wikidict-language-registry-v2\n# content-language\ten\n# mediawiki\nen\tEnglish\ten\teng\n# iso-639-3\n" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = messages, .data = "# wikidict-interface-messages-v1\n# wiki\tenwiktionary\n# dump-date\t20261001\n# content-language\ten\nen\tscribunto-common-timeout\tV\tFIXTURE CPU LIMIT\n" });
    const cpu_module =
        \\local p = {}
        \\function p.pure()
        \\    xpcall(function()
        \\        pcall(function() while true do end end)
        \\    end, function() return "HANDLER RAN" end)
        \\    return "CAUGHT LIMIT"
        \\end
        \\function p.syl()
        \\    -- Exact non-progressing pattern/replacement from bnwiki Module:syl-translit rev325704.
        \\    local word = "ꠤꠘꠣꠠꠝꠣꠇ"
        \\    local c, v = "[ꠇ-ꠊꠌ-ꠢ]", "[ꠣ-ꠧꠀꠁꠃ-ꠅ]"
        \\    local pat = "(" .. v .. c .. v .. c .. ")(" .. c .. "ঁ?" .. v .. ")"
        \\    while mw.ustring.match(word, pat) do
        \\        word = mw.ustring.gsub(word, pat, "%1%2")
        \\    end
        \\    return "BAD TERMINATION"
        \\end
        \\function p.finite()
        \\    local n = 0
        \\    for i = 1, 1000 do n = n + i end
        \\    assert(n == 500500)
        \\    return "FINITE CONTROL"
        \\end
        \\return p
    ;
    try writePages(h.io, h.a, dump, &.{
        .{ .title = "cpu-pure", .ns = 0, .id = 1, .body = "==English==\n# A{{#invoke:CpuBudget|pure}}B\n# Exhausted page: {{#iferror:{{#invoke:CpuBudget|finite}}|LIMIT REMAINS|BAD RESET}}\n" },
        .{ .title = "cpu-fresh", .ns = 0, .id = 2, .body = "==English==\n# {{#invoke:CpuBudget|finite}}\n" },
        .{ .title = "cpu-syl", .ns = 0, .id = 3, .body = "==English==\n# Before {{#invoke:CpuBudget|syl}} after\n" },
        .{ .title = "Module:CpuBudget", .ns = 828, .id = 4, .model = "Scribunto", .body = cpu_module },
    });
    _ = try h.run(&.{ pipeline, dump, root, "--namespace-registry-snapshot", namespaces, "--language-registry-snapshot", languages, "--interface-messages-snapshot", messages, "--llvm-workers", "1", "--page-workers", "1" }, 0);
    _ = try verifyFixture(h, verifier, root, null);
    const pure = try h.run(&.{ bin, "lookup", "cpu-pure", "--root", root, "--details" }, 0);
    try h.require(std.mem.indexOf(u8, pure, "ALua error in Module:CpuBudget: FIXTURE CPU LIMITB") != null and std.mem.indexOf(u8, pure, "LIMIT REMAINS") != null, "pure compiled loops stop at page CPU quota and preserve surrounding content");
    try h.require(std.mem.indexOf(u8, pure, "CAUGHT LIMIT") == null and std.mem.indexOf(u8, pure, "HANDLER RAN") == null, "Lua pcall and xpcall cannot catch the CPU quota");
    const fresh = try h.run(&.{ bin, "lookup", "cpu-fresh", "--root", root, "--details" }, 0);
    try h.require(std.mem.indexOf(u8, fresh, "FINITE CONTROL") != null and std.mem.indexOf(u8, fresh, "Lua error") == null, "the next page receives a fresh CPU budget");
    const syl = try h.run(&.{ bin, "lookup", "cpu-syl", "--root", root, "--details" }, 0);
    try h.require(std.mem.indexOf(u8, syl, "Before Lua error in Module:CpuBudget: FIXTURE CPU LIMIT after") != null, "pinned Sylheti identity substitution loop becomes a visible Scribunto timeout");
}

fn japaneseParserAliasProbe(h: *Harness, pipeline: []const u8, verifier: []const u8, bin: []const u8, dir: []const u8) !void {
    const root = try std.fs.path.join(h.a, &.{ dir, "japanese-dictionary" });
    const dump = try std.fs.path.join(h.a, &.{ dir, "japanese.xml" });
    const namespaces = try std.fs.path.join(h.a, &.{ dir, "japanese-namespaces.tsv" });
    const languages = try std.fs.path.join(h.a, &.{ dir, "japanese-languages.tsv" });
    const magic = try std.fs.path.join(h.a, &.{ dir, "japanese-magic-words.tsv" });
    try std.Io.Dir.cwd().writeFile(h.io, .{
        .sub_path = namespaces,
        .data = "# wikidict-namespace-registry-v1\n# wiki\tjawiktionary\n# dump-date\t20261001\n# content-language\tja\n" ++
            "0\t\t\tfirst-letter\t0\t1\t0\twikitext\tmain\tentries\n" ++
            "10\tテンプレート\tTemplate\tcase-sensitive\t1\t0\t0\twikitext\tcompile_only\ttemplates\n" ++
            "14\tカテゴリ\tCategory\tfirst-letter\t1\t0\t0\twikitext\tcompile_only\tcategories\n",
    });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = languages, .data = "# wikidict-language-registry-v2\n# content-language\tja\n# mediawiki\nja\t日本語\tja\tjpn\n# iso-639-3\n" });
    try std.Io.Dir.cwd().writeFile(h.io, .{
        .sub_path = magic,
        // Register the insensitive parser alias first; the exact sensitive
        // title-function match must still win across the two function families.
        .data = "# wikidict-magic-words-v2\n# wiki\tjawiktionary\n# dump-date\t20261001\n# content-language\tja\n" ++
            "ns\t0\t名前空間:\nnamespace\t1\t名前空間\nns\t0\t空間：\n",
    });
    try writePages(h.io, h.a, dump, &.{.{ .title = "単語", .ns = 0, .id = 1, .body = "==日本語==\n# Cross-family collision: {{名前空間:Template:Child}}\n# Fullwidth namespace alias: {{空間：10}}\n" }});
    _ = try h.run(&.{ pipeline, dump, root, "--namespace-registry-snapshot", namespaces, "--language-registry-snapshot", languages, "--magic-words-snapshot", magic, "--llvm-workers", "1", "--page-workers", "1" }, 0);
    _ = try verifyFixture(h, verifier, root, null);
    const word = try h.run(&.{ bin, "lookup", "単語", "--root", root, "--language", "日本語", "--details" }, 0);
    try h.require(std.mem.indexOf(u8, word, "Cross-family collision: テンプレート") != null, "sensitive Japanese title alias wins over an insensitive parser alias");
    try h.require(std.mem.indexOf(u8, word, "Fullwidth namespace alias: テンプレート") != null, "captured fullwidth colon aliases resolve before native publication");
}

fn localizedEditionProbe(h: *Harness, pipeline: []const u8, verifier: []const u8, bin: []const u8, dir: []const u8) !void {
    const namespaces = @import("namespace_registry");
    const german_root = try std.fs.path.join(h.a, &.{ dir, "german-dictionary" });
    const german_xml = try std.fs.path.join(h.a, &.{ dir, "german.xml" });
    const german_ns = try std.fs.path.join(h.a, &.{ dir, "german-namespaces.tsv" });
    const german_languages = try std.fs.path.join(h.a, &.{ dir, "german-languages.tsv" });
    const german_magic = try std.fs.path.join(h.a, &.{ dir, "german-magic-words.tsv" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = german_ns, .data = namespaces.german_test_fixture });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = german_languages, .data = "# wikidict-language-registry-v2\n# content-language\tde\n# mediawiki\nde\tDeutsch\tde\tdeu\n# iso-639-3\n" });
    // Collision precedence follows MediaWiki registration order, not TSV row order.
    try std.Io.Dir.cwd().writeFile(h.io, .{
        .sub_path = german_magic,
        .data = "# wikidict-magic-words-v1\n# wiki\tdewiktionary\n# dump-date\t20261001\n# content-language\tde\n" ++
            "pagename\t1\tSEITENNAME\npagename\t1\tPAGENAME\n" ++
            "pagename\t1\tCOLLISION\nbasepagename\t1\tCOLLISION\n" ++
            "basepagename\t1\tREVERSED_COLLISION\npagename\t1\tREVERSED_COLLISION\n",
    });
    const redirect_probe_source =
        \\return {run=function()
        \\    local target = require('Modul:i18n')
        \\    assert(target.wrapper_runs == 0 and package.loaded['Modul:I18n'] == nil)
        \\    local wrapper = require('Modul:WrapperChain')
        \\    assert(wrapper == target and target.wrapper_runs == 1)
        \\    assert(package.loaded['Modul:WrapperChain'] == wrapper)
        \\    assert(require('Modul:WrapperAlias') == wrapper)
        \\    assert(require('Modul:I18n') == wrapper and target.wrapper_runs == 1)
        \\    assert(require('Module:I18n') == wrapper and target.wrapper_runs == 1)
        \\    assert(package.loaded['Modul:I18n'] == wrapper)
        \\    assert(package.loaded['Modul:i18n'] == target)
        \\    local upper_override = {kind='upper override'}
        \\    package.loaded['Modul:I18n'] = upper_override
        \\    assert(require('Modul:I18n') == upper_override)
        \\    assert(require('Modul:i18n') == target)
        \\    package.loaded['Modul:I18n'] = wrapper
        \\    local lower_override = {kind='lower override'}
        \\    package.loaded['Modul:i18n'] = lower_override
        \\    assert(require('Modul:i18n') == lower_override)
        \\    assert(require('Modul:I18n') == wrapper and target.wrapper_runs == 1)
        \\    package.loaded['Modul:i18n'] = target
        \\    local cycle = require('Modul:CycleAlias')
        \\    assert(cycle.kind == 'compiled cycle' and cycle == require('Modul:CycleWrapper'))
        \\    local ok = pcall(require, 'Modul:RedirectCycleA')
        \\    assert(not ok)
        \\    ok = pcall(require, 'Modul:RedirectCycleB')
        \\    assert(not ok)
        \\    return 'case-sensitive wrapper lifecycle verified'
        \\end}
    ;
    try writePages(h.io, h.a, german_xml, &.{
        .{ .title = "Wort", .ns = 0, .id = 1, .body = "==Deutsch==\n===Substantiv===\n# {{:Template:Probe}}\n" ++
            "# Local title magic: {{SEITENNAME}} / {{PAGENAME}} / {{SEITENNAME:Vorlage:Other}} / {{SEITENNAME:{{MagicTarget}}}}\n" ++
            "# Template collisions: {{SEITENNAME|argument}} / {{PAGENAME|argument}} / {{Seitenname}} / {{FULLPAGENAME}}\n" },
        .{ .title = "Vorlage:Probe", .ns = 10, .id = 2, .body = "{{#in<!-- join -->voke:Probe|run}}" },
        .{ .title = "Modul:Probe", .ns = 828, .id = 3, .body = "local export = {}; function export.run(frame) " ++
            "assert(require('math') == math); local ns = mw.site.namespaces; " ++
            "assert(ns.Template.name == 'Vorlage' and ns.Module.name == 'Modul'); " ++
            "assert(ns.Rhymes == nil and ns[106].name == 'Reim'); " ++
            "assert(mw.title.new('Module:Data').prefixedText == 'Modul:Data'); " ++
            "local data = require('Module:Alias'); " ++
            "assert(mw.loadData('Modul:Data').word == data.word); " ++
            "package.loaded['Module:Alias'] = false; local reloaded = require('Module:Alias'); " ++
            "assert(type(reloaded) == 'table' and reloaded.word == data.word, 'false alias reload content'); " ++
            "assert(package.loaded['Module:Alias'] == reloaded, 'false alias reload cache publication'); " ++
            "local raw_override = {word='raw alias override'}; package.loaded['Module:Alias'] = raw_override; " ++
            "assert(require('Module:Alias') == raw_override, 'truthy raw alias override identity'); " ++
            "assert(require('Modul:Data').word == data.word, 'raw alias override preserves canonical content'); " ++
            "package.loaded['Module:Alias'] = reloaded; " ++
            "return data.word .. '; ' .. require('Module:RedirectProbe').run() end; return export" },
        .{ .title = "Modul:Data", .ns = 828, .id = 4, .body = "return {word='localized native module'}" },
        .{ .title = "Modul:Alias", .ns = 828, .id = 5, .body = "#REDIRECT [[Module:Data]]", .redirect = "Module:Data" },
        .{ .title = "Modul:math", .ns = 828, .id = 6, .body = "return {wrong_builtin=true}" },
        .{ .title = "Flexion:Parent/Child", .ns = 108, .id = 7, .body = "Supplemental German inflection.\n" ++
            "Title collision: {{COLLISION}} / {{COLLISION:Vorlage:Parent/Child}}\n" ++
            "Reversed collision: {{REVERSED_COLLISION}} / {{REVERSED_COLLISION:Vorlage:Parent/Child}}\n" },
        .{ .title = "Modul:RedirectProbe", .ns = 828, .id = 8, .body = redirect_probe_source },
        .{ .title = "Modul:i18n", .ns = 828, .id = 9, .body = "return {kind='target', wrapper_runs=0}" },
        .{ .title = "Modul:I18n", .ns = 828, .id = 10, .model = "Scribunto", .redirect = "Module:i18n", .body = "local name = ...; assert(name == 'Modul:I18n'); local target = require('Modul:i18n'); target.wrapper_runs = target.wrapper_runs + 1; return target" },
        .{ .title = "Modul:WrapperAlias", .ns = 828, .id = 11, .redirect = "Module:I18n", .body = "#REDIRECT [[Module:I18n]]" },
        .{ .title = "Modul:WrapperChain", .ns = 828, .id = 12, .redirect = "Module:WrapperAlias", .body = "#REDIRECT [[Module:WrapperAlias]]" },
        .{ .title = "Modul:CycleWrapper", .ns = 828, .id = 13, .model = "Scribunto", .redirect = "Module:CycleAlias", .body = "return {kind='compiled cycle'}" },
        .{ .title = "Modul:CycleAlias", .ns = 828, .id = 14, .redirect = "Module:CycleWrapper", .body = "#REDIRECT [[Module:CycleWrapper]]" },
        .{ .title = "Modul:RedirectCycleA", .ns = 828, .id = 15, .redirect = "Module:RedirectCycleB", .body = "#REDIRECT [[Module:RedirectCycleB]]" },
        .{ .title = "Modul:RedirectCycleB", .ns = 828, .id = 16, .redirect = "Module:RedirectCycleA", .body = "#REDIRECT [[Module:RedirectCycleA]]" },
        .{ .title = "Vorlage:SEITENNAME", .ns = 10, .id = 17, .body = "localized-template-{{{1|default}}}" },
        .{ .title = "Vorlage:Seitenname", .ns = 10, .id = 18, .body = "case-sensitive-template" },
        .{ .title = "Vorlage:FULLPAGENAME", .ns = 10, .id = 19, .body = "unsupported-alias-template" },
        .{ .title = "Vorlage:MagicTarget", .ns = 10, .id = 20, .body = "Vorlage:Nested" },
        .{ .title = "Vorlage:PAGENAME", .ns = 10, .id = 21, .body = "english-template-{{{1|default}}}" },
    });
    _ = try h.run(&.{ pipeline, german_xml, german_root, "--namespace-registry-snapshot", german_ns, "--language-registry-snapshot", german_languages, "--magic-words-snapshot", german_magic, "--llvm-workers", "1", "--page-workers", "1", "--now-unix", "1791072000" }, 0);
    _ = try h.run(&.{ verifier, german_root }, 0);
    const word = try h.run(&.{ bin, "lookup", "Wort", "--root", german_root, "--language", "Deutsch", "--details" }, 0);
    if (std.mem.indexOf(u8, word, "localized native module") == null)
        std.debug.print("localized native fixture lookup output:\n{s}\n", .{word});
    try h.require(std.mem.indexOf(u8, word, "localized native module") != null, "localized templates, invokes, module aliases and raw package overrides survive native compilation");
    try h.require(std.mem.indexOf(u8, word, "case-sensitive wrapper lifecycle verified") != null, "compiled Scribunto redirect wrappers retain distinct identities, cached execution and independent package overrides");
    try h.require(std.mem.indexOf(u8, word, "Local title magic: Wort / Wort / Other / Nested") != null, "edition-local title magic resolves bare names and expanded colon parameters before native publication");
    try h.require(std.mem.indexOf(u8, word, "Template collisions: localized-template-argument / english-template-argument / case-sensitive-template / unsupported-alias-template") != null, "title aliases respect pipe arguments, exact case and the authoritative edition snapshot");
    const inflection = try h.run(&.{ bin, "lookup", "Flexion:Parent/Child", "--root", german_root, "--kind", "supplemental", "--details" }, 0);
    try h.require(std.mem.indexOf(u8, inflection, "Supplemental German inflection") != null, "custom German subject namespaces are retained");
    try h.require(std.mem.indexOf(u8, inflection, "Title collision: Parent/Child / Parent") != null, "bare and colon title collisions follow distinct MediaWiki registration orders");
    try h.require(std.mem.indexOf(u8, inflection, "Reversed collision: Parent/Child / Parent") != null, "reversing case-sensitive alias rows preserves native collision precedence");
    const french_root = try std.fs.path.join(h.a, &.{ dir, "french-dictionary" });
    const french_xml = try std.fs.path.join(h.a, &.{ dir, "french.xml" });
    const french_ns = try std.fs.path.join(h.a, &.{ dir, "french-namespaces.tsv" });
    const french_languages = try std.fs.path.join(h.a, &.{ dir, "french-languages.tsv" });
    const french_files = try std.fs.path.join(h.a, &.{ dir, "french-file-metadata.tsv" });
    const french_interwiki = try std.fs.path.join(h.a, &.{ dir, "french-interwiki.tsv" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = french_ns, .data = namespaces.french_test_fixture });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = french_languages, .data = "# wikidict-language-registry-v2\n# content-language\tfr\n# mediawiki\nfr\tfrançais\tfr\tfra\n# iso-639-3\n" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = french_files, .data = "Fichier:Example.svg\t1\t640\t480\nFichier:Missing.svg\t0\t0\t0\n" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = french_interwiki, .data = "en\t1\t0\t0\t0\thttps://en.wiktionary.org/wiki/$1\n" });
    const french_dates = try std.fs.path.join(h.a, &.{ dir, "french-date-numbering.tsv" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = french_dates, .data = "# wikidict-date-numbering-v1\n# wiki\tfrwiktionary\n# dump-date\t20261001\n# content-language\tfr\n# timezone\tUTC\n# profiles\t4\nD\tbn\t০\t১\t২\t৩\t৪\t৫\t৬\t৭\t৮\t৯\nD\ten\t0\t1\t2\t3\t4\t5\t6\t7\t8\t9\nD\tfr\t0\t1\t2\t3\t4\t5\t6\t7\t8\t9\nU\tzz-unknown\tinvalid-glyphs\n" });
    const french_date_messages = try std.fs.path.join(h.a, &.{ dir, "french-date-messages.tsv" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = french_date_messages, .data = "# wikidict-interface-messages-v1\n# wiki\tfrwiktionary\n# dump-date\t20261001\n# content-language\tfr\nbn\tmarch\tV\tমার্চ\nen\tmarch\tV\tsite-specific March\nfr\tmarch\tV\tmars\n" });
    try writePages(h.io, h.a, french_xml, &.{
        .{ .title = "mot", .ns = 0, .id = 11, .body = "==français==\n# Un mot. [[Catégorie:Exemple]]\n" ++
            "# {{#invoke:MetadataProbe|run}}\n" ++
            "# Foreign title alias: {{SEITENNAME}}\n" ++
            "# {{#ifexist:Média:Example.svg|existing-media-confirmed|wrong-existing-media}} / {{#ifexist:Media:Missing.svg|wrong-missing-media|missing-media-confirmed}}\n" },
        .{ .title = "Thésaurus:mot", .ns = 106, .id = 12, .body = "French thesaurus content." },
        .{ .title = "Conjugaison:aller", .ns = 116, .id = 13, .body = "French conjugation content." },
        .{ .title = "Racine:aller", .ns = 118, .id = 14, .body = "French root content." },
        .{ .title = "Module:MetadataProbe", .ns = 828, .id = 15, .body = "return {run=function() " ++
            "local bn = mw.language.new('bn'); local fr = mw.getContentLanguage(); " ++
            "assert(mw.language.new('en'):formatDate('j F Y', '2024-03-27') == '27 site-specific March 2024'); " ++
            "assert(fr:formatDate('j F Y', '2024-03-27') == '27 mars 2024'); " ++
            "assert(bn:formatDate('j F Y', '2024-03-27') == '২৭ মার্চ ২০২৪'); " ++
            "assert(bn:formatDate('Y-m-d', '30th June 1982') == '১৯৮২-০৬-৩০'); " ++
            "assert(bn:formatDate('Y-m-d', 'Dec.1921') == '১৯২১-১২-০১'); " ++
            "for _, input in ipairs({'30th 06 1982', 'Dec.+921', '১৩ এপ্রিল ২০১৫', '০১-০১-২০২২', '14 মার্চ 1927'}) do " ++
            "local date_ok, date_err = pcall(function() return bn:formatDate('Y-m-d', input) end); " ++
            "assert(not date_ok and tostring(date_err):find('InvalidDate', 1, true)); end; " ++
            "assert(bn:formatDate('U xnU', '@1234567890') == '১২৩৪৫৬৭৮৯০ 1234567890'); " ++
            "assert(bn:formatDate('U', '@-1') == '-1'); " ++
            "assert(bn:formatDate('xnF j j', '2024-03-27') == 'মার্চ 27 ২৭'); " ++
            "assert(bn:formatDate('Y', '2024-03-27', true) == '২০২৪'); " ++
            "local missing_ok, missing_err = pcall(function() return mw.language.new('zz'):formatDate('Y', '2024-03-27') end); " ++
            "assert(not missing_ok and tostring(missing_err):find('DateNumberingSnapshotMissing', 1, true)); " ++
            "local unknown_ok, unknown_err = pcall(function() return mw.language.new('zz-unknown'):formatDate('Y', '2024-03-27') end); " ++
            "assert(not unknown_ok and tostring(unknown_err):find('DateNumberingUnsupported', 1, true)); " ++
            "local cal_ok, cal_err = pcall(function() return bn:formatDate('xiY', '2024-03-27') end); " ++
            "assert(not cal_ok and tostring(cal_err):find('UnsupportedDateCalendar', 1, true)); " ++
            "for _, input in ipairs({':en:#Etymology 2', 'en:#Etymology_2'}) do " ++
            "local title = mw.title.new(input); " ++
            "assert(title.text == '' and title.prefixedText == 'en:' and title.fullText == 'en:#Etymology 2'); " ++
            "assert(title.fragment == 'Etymology 2' and title.interwiki == 'en'); " ++
            "assert(title.isExternal and not title.isLocal and not title.exists and title:getContent() == nil); end; " ++
            "assert(mw.title.new('  : en : #Etymology_2  ', 10).fullText == 'en:#Etymology 2'); " ++
            "assert(mw.title.new(':en:read').prefixedText == 'en:read'); " ++
            "assert(mw.title.new(':en:').fullText == 'en:'); " ++
            "assert(mw.title.new('::en:read') == nil and mw.title.new('en:::read') == nil and mw.title.new(':en:bad[title') == nil); " ++
            "local batch = mw.title.newBatch({':en:#Etymology 2', ':en:read'}):lookupExistence():getTitles(); " ++
            "assert(batch[1].fullText == 'en:#Etymology 2' and batch[2].prefixedText == 'en:read'); " ++
            "assert(mw.title.new('Thésaurus:mot').isContentPage); " ++
            "assert(mw.title.new('Annexe:missing').isContentPage); " ++
            "assert(not mw.title.new('Discussion Thésaurus:mot').isContentPage); " ++
            "assert(mw.title.new('Sujet:missing').contentModel == 'flow-board'); " ++
            "for _, prefix in ipairs({'Fichier:', 'File:', 'Image:', 'Média:', 'Media:'}) do " ++
            "local present = mw.title.new(prefix .. 'Example.svg'); " ++
            "assert(present.file.exists and present.fileExists); " ++
            "assert(present.file.width == 640 and present.file.height == 480); " ++
            "local absent = mw.title.new(prefix .. 'Missing.svg'); " ++
            "assert(not absent.file.exists and not absent.fileExists); " ++
            "if prefix == 'Média:' or prefix == 'Media:' then assert(present.exists and not absent.exists) end; " ++
            "end; return 'French native metadata verified / ' .. bn:formatDate('j F Y', '2024-03-27') end}" },
        .{ .title = "Modèle:SEITENNAME", .ns = 10, .id = 16, .body = "French ordinary template" },
    });
    _ = try h.run(&.{ pipeline, french_xml, french_root, "--namespace-registry-snapshot", french_ns, "--language-registry-snapshot", french_languages, "--file-metadata-snapshot", french_files, "--interwiki-map-snapshot", french_interwiki, "--date-numbering-snapshot", french_dates, "--interface-messages-snapshot", french_date_messages, "--llvm-workers", "1", "--page-workers", "1", "--now-unix", "1791072000" }, 0);
    _ = try h.run(&.{ verifier, french_root }, 0);
    const thesaurus = try h.run(&.{ bin, "lookup", "mot", "--root", french_root, "--kind", "thesaurus", "--details" }, 0);
    try h.require(std.mem.indexOf(u8, thesaurus, "French thesaurus content") != null, "French namespace106 routes to thesaurus rather than English rhymes");
    for ([_][]const u8{ "Conjugaison:aller", "Racine:aller" }) |title| {
        const text = try h.run(&.{ bin, "lookup", title, "--root", french_root, "--kind", "supplemental", "--details" }, 0);
        try h.require(std.mem.indexOf(u8, text, "content") != null, "distinct supplemental namespace titles do not collide");
    }
    const french_word = try h.run(&.{ bin, "lookup", "mot", "--root", french_root, "--language", "français", "--details" }, 0);
    try h.require(std.mem.indexOf(u8, french_word, "Catégorie:Exemple") == null, "localized category membership stays metadata rather than visible prose");
    try h.require(std.mem.indexOf(u8, french_word, "French native metadata verified") != null, "localized content flags, default models and file metadata survive native compilation");
    try h.require(std.mem.indexOf(u8, french_word, "২৭ মার্চ ২০২৪") != null, "captured locale names and digits survive native Lua compilation and stored reader output");
    try h.require(std.mem.indexOf(u8, french_word, "Foreign title alias: French ordinary template") != null, "German title aliases do not become global magic words in a different edition");
    try h.require(std.mem.indexOf(u8, french_word, "existing-media-confirmed") != null and std.mem.indexOf(u8, french_word, "missing-media-confirmed") != null, "localized media existence uses the pinned file snapshot");

    const supplemental_path = try std.fs.path.join(h.a, &.{ french_root, "supplemental.wikblb" });
    const complete = try std.Io.Dir.cwd().readFileAlloc(h.io, supplemental_path, h.a, .limited(1024 * 1024));
    const smaller = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ german_root, "supplemental.wikblb" }), h.a, .limited(1024 * 1024));
    errdefer std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = supplemental_path, .data = complete }) catch {};
    // The German blob is valid but has one record; French coverage requires two.
    for ([_]?[]const u8{ null, smaller }) |replacement| {
        if (replacement) |bytes| {
            try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = supplemental_path, .data = bytes });
        } else try std.Io.Dir.cwd().deleteFile(h.io, supplemental_path);
        const rejected = try std.process.run(h.a, h.io, .{
            .argv = &.{ verifier, french_root },
            .stdout_limit = .limited(1024 * 1024),
            .stderr_limit = .limited(1024 * 1024),
            .timeout = (std.Io.Timeout{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } }).toDeadline(h.io),
        });
        try h.require(rejected.term == .exited and rejected.term.exited == 1 and std.mem.indexOf(u8, rejected.stderr, "NamespaceCoverageRecordMismatch") != null, "missing or incomplete feature blobs fail namespace record coverage");
        h.checks += 1;
    }
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = supplemental_path, .data = complete });
    _ = try h.run(&.{ verifier, french_root }, 0);
}

fn usageRebuildProbe(h: *Harness, extractor: []const u8, dir: []const u8) !void {
    const root = try std.fs.path.join(h.a, &.{ dir, "usage-rebuild" });
    try std.Io.Dir.cwd().createDirPath(h.io, root);
    const ns = try std.fs.path.join(h.a, &.{ root, "namespace-registry.tsv" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = ns, .data = @import("namespace_registry").english_test_fixture });
    const dump = try std.fs.path.join(h.a, &.{ dir, "usage.xml" });
    try writePages(h.io, h.a, dump, &.{
        .{ .title = "word", .ns = 0, .id = 1, .body = "==English==\n# {<!--join-->{:User:Example}}" },
        .{ .title = "User:Example", .ns = 2, .id = 2, .body = "{{Probe}}" },
        .{ .title = "Template:Probe", .ns = 10, .id = 3, .body = "{{#invoke:Probe|run}}" },
        .{ .title = "Module:Probe", .ns = 828, .id = 4, .body = "return {run=function() return 'ok' end}" },
        .{ .title = "word", .ns = 0, .id = 5, .body = "==English==\n# {{Probe}}" },
    });
    _ = try h.run(&.{ extractor, dump, root, "--page-index" }, 0);
    const names = [_][]const u8{ "manifest.jsonl", "module-redirects.tsv", "page-index.tsv", "page-title-index.bin", "template-source.bin", "template-source.idx", "modules/4.lua", "compiler-inputs.ready", "lua-usage.tsv", "extraction-source.json" };
    var before: [names.len][]const u8 = undefined;
    for (names, 0..) |name, i| before[i] = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ root, name }), h.a, .limited(8 * 1024 * 1024));
    const worker = try std.fs.path.join(h.a, &.{ root, "dict-bundle-expander" });
    const incomplete = try std.fs.path.join(h.a, &.{ root, ".incomplete" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = worker, .data = "synthetic worker witness" });
    _ = try h.run(&.{ extractor, dump, root, "--usage-only" }, 0);
    try h.require(!exists(h.io, incomplete), "identical usage preserves native readiness");
    for (names, 0..) |name, i| {
        const after = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ root, name }), h.a, .limited(8 * 1024 * 1024));
        try h.require(std.mem.eql(u8, before[i], after), "usage-only preserves all extraction assets and exact usage");
    }
    const replacement = try std.fs.path.join(h.a, &.{ dir, "different-usage.xml" });
    const raw = try std.Io.Dir.cwd().readFileAlloc(h.io, dump, h.a, .limited(8 * 1024 * 1024));
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = replacement, .data = raw });
    _ = try h.run(&.{ extractor, replacement, root, "--usage-only" }, 1);
    const usage = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ root, "lua-usage.tsv" }), h.a, .limited(8 * 1024 * 1024));
    try h.require(std.mem.eql(u8, before[8], usage), "different source preserves old usage");
    const lock = try std.Io.Dir.cwd().openFile(h.io, try std.fs.path.join(h.a, &.{ root, ".compiler-inputs.lock" }), .{ .lock = .shared });
    _ = try h.run(&.{ extractor, dump, root, "--usage-only" }, 1);
    lock.close(h.io);
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = incomplete, .data = "building" });
    _ = try h.run(&.{ extractor, dump, root, "--usage-only" }, 1);
    try std.Io.Dir.cwd().deleteFile(h.io, incomplete);
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = try std.fs.path.join(h.a, &.{ root, "lua-usage.tsv" }), .data = "# stale graph\n" });
    _ = try h.run(&.{ extractor, dump, root, "--usage-only" }, 0);
    try h.require(exists(h.io, incomplete), "changed usage invalidates linked native worker");
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(a);
    if (argv.len != 9) return error.Usage;
    const bin = argv[1];
    const pipeline = argv[2];
    const verifier = argv[3];
    const dir = try std.fmt.allocPrint(a, "{s}/bundle-integration-{d}-{d}", .{
        argv[4], std.os.linux.getpid(), std.Io.Clock.awake.now(init.io).toNanoseconds(),
    });
    try std.Io.Dir.cwd().createDirPath(init.io, dir);
    var h: Harness = .{ .a = a, .io = init.io };

    try usageRebuildProbe(&h, argv[8], dir);
    try compilerPipelineProbe(&h, argv[5], argv[7], dir);
    try localizedEditionProbe(&h, pipeline, verifier, bin, dir);
    try unclassifiedLanguageProbe(&h, pipeline, verifier, bin, dir);
    try structuredWikibaseProbe(&h, pipeline, verifier, bin, dir);
    try japaneseParserAliasProbe(&h, pipeline, verifier, bin, dir);
    try contentLanguageCaseProbe(&h, pipeline, verifier, bin, dir);
    try preprocessingLiteralBoundaryProbe(&h, pipeline, verifier, bin, dir);
    try loadDataCacheProbe(&h, pipeline, verifier, bin, dir);
    try scriptCpuBudgetProbe(&h, pipeline, verifier, bin, dir);
    try deadlineProbe(init.io, a, dir);
    try startupHandshakeProbe(&h, dir);
    try failureMetadataProbe(&h, dir);
    try expansionFallbackProbe(&h, argv[6], verifier, bin, dir);
    try poemPhaseProbe(&h, pipeline, argv[6], verifier, bin, dir);
    try missingDependencyOccurrenceProbe(&h, pipeline, verifier, dir);
    try abbreviationInteropProbe(&h, verifier, bin, dir);
    h.checks += 1;

    const dump = try std.fs.path.join(a, &.{ dir, "fixture.xml" });
    try writeFixture(init.io, a, dump);

    // Small editions may use no Lua at all; they still need a native bundle worker.
    const plain_dump = try std.fs.path.join(a, &.{ dir, "plain.xml" });
    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = plain_dump,
        .data = "<mediawiki><page><title>plain</title><ns>0</ns><id>1</id><revision><id>1</id>" ++
            "<timestamp>2026-09-01T00:00:00Z</timestamp><contributor><username>Test</username></contributor>" ++
            "<model>wikitext</model><format>text/x-wiki</format><text>==English==\n===Noun===\n# A plain word.\n</text></revision></page></mediawiki>",
    });
    const language_registry = try std.fs.path.join(a, &.{ dir, "language-registry.tsv" });
    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = language_registry,
        .data = "# wikidict-language-registry-v2\n" ++
            "# content-language\ten\n" ++
            "# mediawiki\n" ++
            "en\tEnglish\ten\teng\n" ++
            "# iso-639-3\n",
    });
    const namespace_registry = try std.fs.path.join(a, &.{ dir, "namespace-registry.tsv" });
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = namespace_registry, .data = @import("namespace_registry").english_test_fixture });
    const plain_root = try std.fs.path.join(a, &.{ dir, "plain-dictionary" });
    _ = try h.run(&.{ pipeline, plain_dump, plain_root, "--namespace-registry-snapshot", namespace_registry, "--language-registry-snapshot", language_registry, "--expander-only", "--now-unix", "1791072000" }, 0);
    const plain_expander_root = try std.fs.path.join(a, &.{ plain_root, ".bundle-expander" });
    const plain_executable = try std.fs.path.join(a, &.{ plain_expander_root, "dict-bundle-expander" });
    {
        const inherited = try std.posix.getrlimit(.AS);
        var worker = expander.Worker.init(init.io, plain_expander_root, plain_executable, plain_dump);
        defer worker.deinit();
        worker.now_unix = 1791072000;
        const expanded = (try worker.expand(a, 0, try fixturePageIdentity(worker.io, a, worker.root, 0, "plain"), "plain", "==English==\n===Noun===\n# A plain word.\n")) orelse return error.UnexpectedSkip;
        try h.require(std.mem.indexOf(u8, expanded.source, "A plain word.") != null and worker.generation == 1 and worker.oom_retry_attempts == 0, "plain real worker completes its first request");
        const child = worker.child orelse return error.MissingLiveWorker;
        const pid = child.id orelse return error.MissingLivePid;
        var observed: std.os.linux.rlimit = undefined;
        // Engine.init has completed and the protocol keeps this child alive.
        // Read its limits without changing either inherited value or allocating
        // a large payload; virtual memory is not the resident watchdog budget.
        try h.require(std.os.linux.errno(std.os.linux.prlimit(pid, .AS, null, &observed)) == .SUCCESS, "read live worker address-space limits after asset loading");
        try h.require(observed.cur == inherited.cur and observed.max == inherited.max, "worker preserves inherited soft and hard address-space limits");
        try emptyHeadingProvenanceProbe(&h, &worker, dir);
    }
    // Finish the same prepared fixture through the pipeline's encoding phase.
    _ = try h.run(&.{ argv[6], plain_dump, plain_root, "--expander-root", plain_expander_root, "--workers", "1", "--expansion-timeout-ms", "60000", "--now-unix", "1791072000" }, 0);
    try std.Io.Dir.cwd().deleteTree(init.io, plain_expander_root);
    try std.Io.Dir.cwd().deleteFile(init.io, try std.fs.path.join(a, &.{ plain_root, ".incomplete" }));
    _ = try h.run(&.{ verifier, plain_root }, 0);

    const existing_root = try std.fs.path.join(a, &.{ dir, "existing-dictionary" });
    try std.Io.Dir.cwd().createDir(init.io, existing_root, .default_dir);
    _ = try h.run(&.{ pipeline, dump, existing_root }, 1);
    const existing_marker = try std.fs.path.join(a, &.{ existing_root, ".incomplete" });
    try h.require(!exists(init.io, existing_marker), "existing output directory stays untouched");

    const failed_root = try std.fs.path.join(a, &.{ dir, "failed-dictionary" });
    const missing_dump = try std.fs.path.join(a, &.{ dir, "missing.xml" });
    _ = try h.run(&.{ pipeline, missing_dump, failed_root }, 1);
    const failed_marker = try std.fs.path.join(a, &.{ failed_root, ".incomplete" });
    try h.require(exists(init.io, failed_marker), "failed build retains incomplete marker");

    const category_snapshot = try std.fs.path.join(a, &.{ dir, "category-tree.tsv" });
    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = category_snapshot,
        .data = "Integration_categories\tmain\tmouse\nIntegration_categories\tpages\tmouse\tTalk:Category discussion\tCategory:Nested category\n",
    });
    const message_snapshot = try std.fs.path.join(a, &.{ dir, "interface-messages.tsv" });
    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = message_snapshot,
        .data = "# wikidict-interface-messages-v1\n# wiki\tenwiktionary\n# dump-date\t20261001\n# content-language\ten\n" ++
            "en\tdefinitely-missing-message\tM\n",
    });
    const root = try std.fs.path.join(a, &.{ dir, "dictionary" });
    const redirect_snapshot = try std.fs.path.join(a, &.{ dir, "page-redirects.tsv" });
    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = redirect_snapshot,
        .data = "# wikidict-page-redirects-v1\n# wiki\tenwiktionary\n# dump-date\t20261001\n# sql-sha256\t0000000000000000000000000000000000000000000000000000000000000000\n" ++
            "4\t828\t496e746567726174696f6e466f726d7344617461\t\t\n" ++
            "11\t10\t73686f772d666f726d73\t\t466f726d73\n" ++
            "24\t0\t536861726564\t\t65cc81\n" ++
            "5000\t0\t416273656e745f61727469636c65\t\t\n# end\t4\n",
    });
    // This main fixture authors SERVER/SERVERNAME and must supply its edition
    // URL metadata just like the existing structured Arabic fixture does.
    const site_info = try std.fs.path.join(a, &.{ dir, "siteinfo.raw.json" });
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = site_info, .data = "{\"query\":{\"general\":{\"wikiid\":\"enwiktionary\",\"lang\":\"en\",\"server\":\"//en.wiktionary.org\",\"script\":\"/w/index.php\",\"articlepath\":\"/wiki/$1\"}}}" });
    _ = try h.run(&.{ pipeline, dump, root, "--namespace-registry-snapshot", namespace_registry, "--page-redirects-snapshot", redirect_snapshot, "--category-tree-snapshot", category_snapshot, "--interface-messages-snapshot", message_snapshot, "--language-registry-snapshot", language_registry, "--site-info-snapshot", site_info, "--llvm-workers", "1", "--page-workers", "2" }, 0);
    _ = try h.run(&.{ verifier, root }, 0);
    const language_manifest_path = try std.fs.path.join(a, &.{ root, "languages.tsv" });
    const language_manifest = try std.Io.Dir.cwd().readFileAlloc(init.io, language_manifest_path, a, .limited(4096));
    try h.require(std.mem.indexOf(u8, language_manifest, "\nEnglish\n") != null and std.mem.indexOf(u8, language_manifest, "\nUnclassified\n") != null, "declared English and headingless main content retain separate owner buckets");
    const shared_export = try h.run(&.{ bin, "export", "Shared", "--root", root, "--language", "Unclassified", "--case-sensitive" }, 0);
    var shared_json = try std.json.parseFromSlice(std.json.Value, a, shared_export, .{});
    defer shared_json.deinit();
    const shared_entries = shared_json.value.object.get("entries") orelse return error.InvalidExport;
    try h.require(shared_json.value.object.get("total_matches").?.integer == 1 and shared_entries == .array and shared_entries.array.items.len == 1, "headingless Shared is exported exactly once under Unclassified");
    const shared_entry_json = try std.json.Stringify.valueAlloc(a, shared_entries.array.items[0], .{});
    var shared_entry = try std.json.parseFromSlice(encoder.presentation_types.Entry, a, shared_entry_json, .{});
    defer shared_entry.deinit();
    try h.require(std.mem.eql(u8, shared_entry.value.title, "Shared") and shared_entry.value.language != null and std.mem.eql(u8, shared_entry.value.language.?, "Unclassified") and shared_entry.value.language_code.len == 0, "a headingless main page never inherits the edition's English owner");
    var shared_body: std.Io.Writer.Allocating = .init(a);
    defer shared_body.deinit();
    for (shared_entry.value.sections) |section| {
        for (section.blocks) |block| {
            for (block.spans) |span| {
                try shared_body.writer.writeAll(span.text);
                try shared_body.writer.writeAll(span.trail);
            }
        }
    }
    try h.require(std.mem.eql(u8, shared_body.written(), "shared main transclusion"), "the complete authored headingless Shared body survives Unclassified publication");
    const shared_english = try h.run(&.{ bin, "export", "Shared", "--root", root, "--language", "English", "--case-sensitive" }, 1);
    var shared_english_json = try std.json.parseFromSlice(std.json.Value, a, shared_english, .{});
    defer shared_english_json.deinit();
    try h.require(shared_english_json.value.object.get("total_matches").?.integer == 0 and shared_english_json.value.object.get("entries").?.array.items.len == 0, "headingless Shared has no false English record");

    // This ordinary main page follows the same dump/worker/Writer pipeline as
    // mouse. Keep it in the published artifact for the current CLI/FFI reader hook.
    {
        const styled_export = try h.run(&.{ bin, "export", "StyledHeadingWitness", "--root", root, "--language", "English", "--case-sensitive" }, 0);
        var styled_json = try std.json.parseFromSlice(std.json.Value, a, styled_export, .{});
        defer styled_json.deinit();
        const styled_entries = styled_json.value.object.get("entries") orelse return error.InvalidExport;
        try h.require(styled_json.value.object.get("total_matches").?.integer == 1 and styled_entries == .array and styled_entries.array.items.len == 1, "ordinary styled heading witness has one published English record");
        const styled_entry_json = try std.json.Stringify.valueAlloc(a, styled_entries.array.items[0], .{});
        var styled_entry = try std.json.parseFromSlice(encoder.presentation_types.Entry, a, styled_entry_json, .{});
        defer styled_entry.deinit();
        const entry = styled_entry.value;
        try h.require(entry.organization.lexemes.len == 1, "styled heading retains one lexical layout");
        const lexeme = entry.organization.lexemes[0];
        try h.require(lexeme.section < entry.sections.len and lexeme.definitions.len == 1, "styled heading retains its section and definition ownership");
        const section = entry.sections[lexeme.section];
        try h.require(std.mem.eql(u8, section.title, "Noun") and section.level == 3 and std.mem.eql(u8, section.anchor, "Noun") and section.blocks.len == 3, "styled heading retains its plain label level anchor and final companion array");
        const heading = section.blocks[0];
        try h.require(heading.kind == .heading and heading.level == section.level and std.mem.eql(u8, heading.anchor, section.anchor) and heading.spans.len == 1, "authored styled heading is the addressable first semantic companion");
        const span = heading.spans[0];
        try h.require(span.kind == .text and span.target.len == 0 and std.mem.eql(u8, span.text, "Noun") and span.bold and span.italic and span.foreground != null and std.mem.eql(u8, span.foreground.?, "#ff0000") and std.mem.eql(u8, span.classes, "label") and std.mem.eql(u8, span.language, "fr") and std.mem.eql(u8, span.direction, "rtl"), "unlinked heading preserves authored emphasis RGB class language and direction through Writer and export");
        const sense = lexeme.definitions[0];
        try h.require(std.mem.eql(usize, lexeme.introduction, &.{0}) and sense.block == 1 and std.mem.eql(usize, sense.examples, &.{2}) and section.blocks[1].kind == .definition and section.blocks[2].kind == .example, "styled companion insertion preserves final definition and example indices");
        const styled_text = try h.run(&.{ bin, "lookup", "StyledHeadingWitness", "--root", root, "--language", "English", "--case-sensitive", "--details" }, 0);
        try h.require(std.mem.count(u8, styled_text, "Noun") == 1 and std.mem.count(u8, styled_text, "Styled heading definition.") == 1 and std.mem.count(u8, styled_text, "Styled heading example.") == 1, "current CLI renders authored styled heading definition and example exactly once");
    }

    const forbidden = [_][]const u8{
        ".bundle-expander", "runtime",          "dict-bundle-expander",
        "symbols.wikblb",   "templates.wikblb", "redirects.wikblb",
        "pages.wikblb",
    };
    for (forbidden) |name| {
        const path = try std.fs.path.join(a, &.{ root, name });
        try h.require(!exists(init.io, path), name);
    }
    const incomplete = try std.fs.path.join(a, &.{ root, ".incomplete" });
    try h.require(!exists(init.io, incomplete), "completed bundle marker removed");

    const text = try h.run(&.{ bin, "lookup", "mouse", "--root", root, "--details" }, 0);
    try h.require(std.mem.indexOf(u8, text, "Nullable shapes: nullable shape guards verified") != null, "native nullable table shape hints preserve AND OR not and captured guards");
    const broken_alias = try h.run(&.{ bin, "lookup", "BrokenAlias", "--root", root, "--details" }, 0);
    try h.require(std.mem.indexOf(u8, broken_alias, "alias tail from original source") != null and std.mem.indexOf(u8, broken_alias, "Lua error") == null and std.mem.indexOf(u8, broken_alias, "#invoke") == null, "redirect tails keep original getContent context without executing the ignored redirect label");
    try h.require(std.mem.indexOf(u8, text, "Talk:Category discussion") != null and std.mem.indexOf(u8, text, "Nested category") != null, "default CategoryTree pages mode compiles other namespaces and subcategory links");
    try h.require(std.mem.indexOf(u8, text, "plural mice") != null, "Lua result is baked into data");
    try h.require(std.mem.indexOf(u8, text, "Legacy varargs: legacy varargs verified") != null, "Lua 5.1 legacy vararg tables preserve scope, counts, closures and native AF bold-link behavior");
    try h.require(std.mem.indexOf(u8, text, "Iterator mutation: iterator mutation verified") != null, "compiled pairs preserves existing-key deletion and overwrite across nested iteration and rejects unknown next keys");
    try h.require(std.mem.indexOf(u8, text, "column object text") != null and std.mem.indexOf(u8, text, "many:false12frame object") != null and std.mem.indexOf(u8, text, "conversion caught") != null and std.mem.indexOf(u8, text, "hole caught") != null, "invoke results stringify HTML objects and every return with the active frame, preserving conversion error recovery");
    try h.require(std.mem.indexOf(u8, text, "user-space inflection mouse") != null, "User namespace transclusion and relative child expand before publication");
    try h.require(std.mem.indexOf(u8, text, "User:Absent") != null and std.mem.indexOf(u8, text, "Absent article") != null and std.mem.indexOf(u8, text, "Category:Absent") != null, "missing transclusions in every namespace compile to semantic links");
    try h.require(std.mem.indexOf(u8, text, "private documentation") == null, "User namespace noinclude remains excluded");
    try h.require(std.mem.indexOf(u8, text, "{|") == null and std.mem.indexOf(u8, text, "templatestyles") == null, "wrapped wiki tables survive semantic encoding without source markup");
    try h.require(std.mem.indexOf(u8, text, "Forms from native Lua") != null, "template result is baked into data");
    try h.require(std.mem.indexOf(u8, text, "shared main transclusion") != null, "main-page redirect transclusion is baked into data");
    try h.require(std.mem.indexOf(u8, text, "project namespace transclusion") != null, "namespace-alias transclusion is baked into data");
    try h.require(std.mem.indexOf(u8, text, "Styled kanji: 兇 / 凶") != null, "emphasized HTML compiles to semantic styled text and links");
    try h.require(std.mem.indexOf(u8, text, "Title magic: Wiktionary / Wiktionary talk") != null, "title magic words are resolved before publication");
    try h.require(std.mem.indexOf(u8, text, "Foreign parser aliases: {{#استدعاء:IntegrationExports|ok}} / {{#لو:yes|wrong Arabic if|bad}} / English ordinary namespace template") != null, "Arabic parser aliases remain inert or ordinary templates in the English edition");
    try h.require(std.mem.indexOf(u8, text, "Parser functions: 2013 Apr 08 / 2 January 2010 / γ / ERR") != null, "corpus parser functions are baked into data");
    try h.require(std.mem.indexOf(u8, text, "Synth fork: synth:forked") != null, "synthesized roots materialize in fresh invoke contexts");
    try h.require(std.mem.indexOf(u8, text, "Pure fork: x") != null, "pure-data roots materialize independently in fresh invoke contexts");
    try h.require(std.mem.indexOf(u8, text, "Captured fork: captured:forked") != null, "synthesized callable roots rebuild scalar capture cells in fresh invoke contexts");
    try h.require(std.mem.indexOf(u8, text, "Repair recovery: repaired invoke") != null, "invalid-title invoke retries entity-escaped inline modifiers once");
    try h.require(std.mem.indexOf(u8, text, "Graceful Lua error: Lua error in Module:IntegrationForms: fixture failure") != null, "unrepaired Scribunto failures compile as inert error text");
    try h.require(std.mem.indexOf(u8, text, "Missing export recovery: ERR / ERR / ERR") != null, "missing and non-function Scribunto exports remain recoverable parser errors");
    try h.require(std.mem.indexOf(u8, text, "Preserved invoke boundary: ALua error in Module:IntegrationExports:") != null and std.mem.indexOf(u8, text, "B; next OK") != null, "an uncaught missing export preserves surrounding text and a later valid invoke succeeds");
    try h.require(std.mem.indexOf(u8, text, "Formatting magic: 11,000 / 1234.50 / A_B_x_C") != null, "formatting magic is baked into data");
    try h.require(std.mem.indexOf(u8, text, "Title parts: B / A/B") != null, "titleparts is baked into data");
    try h.require(std.mem.indexOf(u8, text, "Escaped title: A_B/%C3%A9%3Fx / Appendix:A_B/%C3%A9%3Fx") != null, "escaped title magic is baked into data");
    try h.require(std.mem.indexOf(u8, text, "Subpage namespaces: foo / foo/bar") != null, "namespace subpage semantics are baked into data");
    try h.require(std.mem.indexOf(u8, text, "Site magic: //en.wiktionary.org / en.wiktionary.org") != null, "site URL magic is baked into data");
    try h.require(std.mem.indexOf(u8, text, "Revision metadata: 20 / 120 / 20240304050607 / Fixture editor / 22 / Rat editor") != null, "page revision metadata is baked into data");
    try h.require(std.mem.indexOf(u8, text, "ordinary namespace distinct") != null, "Template namespace alias resolves through corpus transclusion");
    try h.require(std.mem.indexOf(u8, text, "Documentation") == null, "noinclude does not leak");
    try h.require(std.mem.indexOf(u8, text, "#invoke") == null, "no executable invoke syntax survives");

    const exported = try h.run(&.{ bin, "export", "mouse", "--root", root, "--language", "English" }, 0);
    var exported_json = try std.json.parseFromSlice(std.json.Value, a, exported, .{});
    defer exported_json.deinit();
    const exported_entries = exported_json.value.object.get("entries") orelse return error.InvalidExport;
    try h.require(exported_entries == .array and exported_entries.array.items.len == 1, "compiled export contains the requested entry");
    const exported_entry = exported_entries.array.items[0].object;
    const display_title = exported_entry.get("display_title") orelse return error.InvalidExport;
    try h.require(display_title == .array and display_title.array.items.len == 1, "DISPLAYTITLE survives publication as semantic spans");
    const display_span = display_title.array.items[0].object;
    try h.require(std.mem.eql(u8, display_span.get("text").?.string, "mouse"), "display-title text remains the canonical page name");
    try h.require(display_span.get("italic").?.bool, "display-title emphasis is compiled into presentation data");
    try h.require(std.mem.eql(u8, exported_entry.get("title").?.string, "mouse"), "display title does not replace the canonical lookup key");
    try h.require(std.mem.eql(u8, exported_entry.get("language_code").?.string, "en"), "language code comes from extracted canonical-name module metadata");

    // Every probe, verifier and ordinary CLI/export assertion has completed.
    // Earlier failures retain this exact owned scratch tree for diagnosis.
    try std.Io.Dir.cwd().deleteTree(init.io, dir);
    std.debug.print(
        "BUNDLE_INTEGRATION_PASS checks={d}: destination refusal, incomplete failure marker, verified pre-expanded Lua/templates, data-only final tree. Scratch removed: {s}\n",
        .{ h.checks, dir },
    );
}

// These probes use the real compiled worker and the production success-record
// codec. The saved .reply files are framed worker records, not a second cache
// format. Replaying them through Writer must agree with normal blob_build.
const poem_collision_token = "\x7fWDPOEM:0:23519a43c66b4c342f25b32e09797ec5f3fc0be388cd8243fb3449afbdce4013\x7f";
const PoemPhaseCase = struct {
    title: []const u8,
    body: []const u8,
    breaks: ?usize = null,
    text: ?[]const u8 = null,
    indent2: ?bool = null,
    no_poem: bool = false,
    empty_phase: bool = false,
};

const returned_nowiki_glyphs = "𓂜𓐰𓏏𓐱𓏭𓅪𓆑";
const returned_nowiki_plain = "[[hidden]] {{PhaseLines}} </nowiki> __NOTOC__ A&B:&#58; C";
const returned_nowiki_wrapped = "left:&#58; " ++ returned_nowiki_glyphs ++ " right [[hidden]] {{PhaseLines}} </nowiki>";
const returned_nowiki_explicit = "left " ++ returned_nowiki_glyphs ++ " right";
const returned_nowiki_pre = "  A\tB\n C [[hidden]] {{PhaseLines}} & : &#58;";
const returned_nowiki_module =
    \\return {
    \\show=function(frame)
    \\ local mode=frame.args[1]
    \\ if mode=="plain" then
    \\  local body="[[hidden]] {{PhaseLines}} </nowiki> __NOTOC__ A&amp;B&#58;&amp;#58;\nC"
    \\  return "<b>"..frame:extensionTag("nowiki",body).."</b>[[cat|after]]"
    \\ elseif mode=="pre" then
    \\  local body="  A\tB\n C [[hidden]] {{PhaseLines}} &amp; &#58; &amp;#58;"
    \\  return "<pre>"..frame:extensionTag("nowiki",body).."</pre>[[cat|after]]"
    \\ end
    \\ local general=frame:preprocess("<hiero>D35:t*y-nDs-f</hiero>")
    \\ if mode=="unstrip" then
    \\  local marker=frame:extensionTag("nowiki","left "..general.." right")
    \\  return mw.text.unstripNoWiki(marker).."[[cat|after]]"
    \\ end
    \\ local body="left&#58;&amp;#58;\n"..general.." right [[hidden]] {{PhaseLines}} </nowiki>"
    \\ return "<code>"..frame:extensionTag("nowiki",body).."</code>[[cat|after]]"
    \\end
    \\}
;

const poem_phase_cases = [_]PoemPhaseCase{
    .{ .title = "PoemRawLines", .body = "<poem>A\n[[cat]]</poem>", .breaks = 1, .text = "A\ncat", .indent2 = false },
    .{ .title = "PoemTemplateLines", .body = "<poem>{{PhaseLines}}</poem>", .breaks = 0, .text = "A cat", .indent2 = false },
    .{ .title = "PoemTagLines", .body = "{{#tag:poem|{{PhaseLines}}}}", .breaks = 1, .text = "A\ncat", .indent2 = false },
    .{ .title = "PoemTemplateIndent", .body = "<poem>{{PhaseIndent}}</poem>", .indent2 = false },
    .{ .title = "PoemTagIndent", .body = "{{#tag:poem|{{PhaseIndent}}}}", .indent2 = true },
    .{ .title = "PoemTemplateSpaces", .body = "<poem>{{PhaseSpaces}}</poem>", .text = "B", .indent2 = false },
    .{ .title = "PoemTagSpaces", .body = "{{#tag:poem|{{PhaseSpaces}}}}", .text = "\xc2\xa0\xc2\xa0B", .indent2 = false },
    .{ .title = "PoemRawProtected", .body = "<poem><nowiki>A\nB</nowiki></poem>", .breaks = 1, .indent2 = false },
    .{ .title = "PoemTagProtected", .body = "{{#tag:poem|<nowiki>A\nB</nowiki>}}", .breaks = 0, .indent2 = false },
    .{ .title = "PoemTemplateProtected", .body = "<poem>{{PhaseProtected}}</poem>", .breaks = 0, .indent2 = false },
    .{ .title = "PoemTagTemplateProtected", .body = "{{#tag:poem|{{PhaseProtected}}}}", .breaks = 0, .indent2 = false },
    .{ .title = "PoemNested", .body = "<poem>Outer\n{{#tag:poem|::[[cat]]}}\nTail</poem>", .text = "Outer\ncat\nTail", .indent2 = true },
    .{ .title = "PoemReference", .body = "<poem>Body<ref>{{#tag:poem|::[[cat]]}}</ref>\nTail</poem><references/>", .indent2 = true },
    .{ .title = "PoemGeneratedTag", .body = "{{#invoke:PhasePoem|generated}}", .no_poem = true, .empty_phase = true },
    .{ .title = "PoemExplicitFrame", .body = "{{#invoke:PhasePoem|explicit}}", .indent2 = true },
    .{ .title = "PoemOwners", .body = "<poem>:English verse</poem>\n==French==\n<poem>::French verse</poem>", .indent2 = false },
    .{ .title = "PoemTitleOnly", .body = "{{DISPLAYTITLE:{{#tag:poem|PoemTitleOnly}}}}\nBody", .no_poem = true },
    .{ .title = "PoemTagQuotedProtected", .body = "{{#tag:poem|<nowiki a='>'>raw</nowiki>}}", .text = "'>raw", .breaks = 0 },
    .{ .title = "PoemInvalidProtectedOpener", .body = "<poem><nowiki/ >{{PhaseLines}}</nowiki></poem>", .breaks = 0 },
    .{ .title = "PoemValidEmptyProtected", .body = "<poem>A<nowiki/>B</poem>", .text = "AB", .breaks = 0 },
    .{ .title = "PoemSelfClosingBoundary", .body = "A<poem/>B" },
    .{ .title = "PoemPairedEmptyBoundary", .body = "A<poem></poem>B" },
    .{ .title = "PoemGeneratedTagInside", .body = "<poem>Head {{#invoke:PhasePoem|generated}} End</poem>", .text = "Head <poem>::cat Tail</poem> End", .breaks = 0, .indent2 = false },
    .{ .title = "PoemNestedTagOpacity", .body = "{{#tag:poem|{{#tag:poem|::[[cat]]\nTail}}}}", .text = "cat\nTail", .breaks = 1, .indent2 = true },
    .{ .title = "PoemForwardReference", .body = "<ref name=x/>\n<poem><ref name=x>note [[cat]]</ref></poem><references/>" },
    .{ .title = "PoemReturnedTitle", .body = "{{#invoke:PhasePoem|title_generated}}", .text = "Body", .no_poem = true },
    .{ .title = "PoemDiscardedReference", .body = "{{#invoke:PhasePoem|discarded_reference}}", .no_poem = true },
    .{ .title = "PoemFirstReference", .body = "<poem><ref name=x>FIRST [[cat]]</ref></poem><ref name=x>LATER [[dog]]</ref><references/>" },
    .{ .title = "PoemNestedInvoke", .body = "{{#invoke:PhasePoemWrapper|run}}", .text = "cat\nTail", .breaks = 1, .indent2 = true },
    .{ .title = "PoemAuthoredTokenCollision", .body = "<poem>A\nB</poem><poem>" ++ poem_collision_token ++ "</poem>", .text = "A\nB\n" ++ poem_collision_token, .breaks = 1 },
    .{ .title = "PoemPlainControl", .body = "Plain body", .text = "Plain body", .no_poem = true },
    .{ .title = "NowikiReturnedPlain", .body = "{{#invoke:PhaseNowiki|show|plain}}", .text = returned_nowiki_plain ++ "after", .breaks = 0, .no_poem = true },
    .{ .title = "NowikiReturnedWrapped", .body = "{{#invoke:PhaseNowiki|show|wrapped}}", .text = returned_nowiki_wrapped ++ "after", .breaks = 0, .no_poem = true },
    .{ .title = "NowikiReturnedExplicit", .body = "{{#invoke:PhaseNowiki|show|unstrip}}", .text = returned_nowiki_explicit ++ "after", .breaks = 0, .no_poem = true },
    .{ .title = "NowikiReturnedPre", .body = "{{#invoke:PhaseNowiki|show|pre}}", .text = returned_nowiki_pre ++ "after", .breaks = 0, .no_poem = true },
    .{ .title = "LayoutGrid", .body = "{{LayoutGrid}}", .no_poem = true },
    .{ .title = "LayoutHeader", .body = "{{LayoutHeader}}", .no_poem = true },
    .{ .title = "LayoutColspan", .body = "{{LayoutColspan}}", .no_poem = true },
    .{ .title = "LayoutRowspan", .body = "{{LayoutRowspan}}", .no_poem = true },
    .{ .title = "LayoutZeroColspan", .body = "{{LayoutZeroColspan}}", .no_poem = true },
    .{ .title = "LayoutZeroRowspan", .body = "{{LayoutZeroRowspan}}", .no_poem = true },
    .{ .title = "LayoutMultiCell", .body = "{{LayoutMultiCell}}", .no_poem = true },
    .{ .title = "LayoutMultiRow", .body = "{{LayoutMultiRow}}", .no_poem = true },
    .{ .title = "LayoutProtected", .body = "{{LayoutProtected}}", .no_poem = true },
};
fn poemFixtureSource(a: std.mem.Allocator, body: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "==English==\n{s}", .{body});
}
fn poemFixtureLanguage(_: ?*const anyopaque, heading: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, heading, "English")) return "en";
    if (std.mem.eql(u8, heading, "French")) return "fr";
    return null;
}
fn poemHasClass(classes: []const u8, wanted: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, classes, " \t\r\n\x0b\x0c");
    while (words.next()) |word| if (std.mem.eql(u8, word, wanted)) return true;
    return false;
}
const PoemObserved = struct {
    text: std.ArrayList(u8) = .empty,
    marked: usize = 0,
    breaks: usize = 0,
    indent2: usize = 0,
    cat_links: usize = 0,
    reference_cat_links: usize = 0,
    ordinary_body_breaks: usize = 0,
    marked_end: bool = false,
    fn spans(self: *PoemObserved, h: *Harness, values: []const encoder.presentation_types.Span, body: bool, reference: bool) !void {
        for (values) |span| {
            const marked = poemHasClass(span.classes, "wikidict-poem");
            if (marked) self.marked += 1;
            if (marked and std.mem.indexOf(u8, span.text, "End") != null) self.marked_end = true;
            if (marked and span.kind == .line_break) self.breaks += 1;
            if (poemHasClass(span.classes, "wikidict-poem-indent-2")) self.indent2 += 1;
            if (span.kind == .link and std.mem.eql(u8, span.target, "cat")) {
                self.cat_links += 1;
                if (reference) self.reference_cat_links += 1;
            }
            if (body) {
                if (span.kind == .line_break and !marked) self.ordinary_body_breaks += 1;
                if (span.kind == .line_break) try self.text.append(h.a, '\n') else try self.text.appendSlice(h.a, span.text);
                try self.text.appendSlice(h.a, span.trail);
            }
        }
    }
    fn figure(self: *PoemObserved, h: *Harness, value: encoder.presentation_types.Figure, body: bool, reference: bool) anyerror!void {
        try self.spans(h, &.{value.content.span()}, body, reference);
        if (value.caption_blocks) |blocks| {
            for (blocks) |child| try self.block(h, child, body, reference);
        } else try self.spans(h, value.caption, body, reference);
    }
    fn flow(self: *PoemObserved, h: *Harness, parts: []const encoder.presentation_types.FlowPart, body: bool, reference: bool) anyerror!void {
        for (parts) |part| switch (part.kind) {
            .@"inline" => try self.spans(h, part.spans, body, reference),
            .figure => try self.figure(h, part.figure.?, body, reference),
            .scope => try self.flow(h, part.scope.?.parts, body, reference),
        };
    }
    fn table(self: *PoemObserved, h: *Harness, value: encoder.presentation_types.Table, body: bool, reference: bool) anyerror!void {
        if (value.caption_blocks) |blocks| {
            for (blocks) |child| try self.block(h, child, body, reference);
        } else try self.spans(h, value.caption, body, reference);
        for (value.rows) |row| for (row.cells) |cell| {
            if (cell.blocks) |blocks| {
                for (blocks) |child| try self.block(h, child, body, reference);
            } else {
                try self.spans(h, cell.spans, body, reference);
                if (cell.nested_table) |nested| try self.table(h, nested, body, reference);
            }
        };
    }
    fn block(self: *PoemObserved, h: *Harness, value: encoder.presentation_types.Block, body: bool, reference: bool) anyerror!void {
        if (value.flow) |parts| try self.flow(h, parts, body, reference) else if (value.figure) |fig|
            try self.figure(h, fig, body, reference)
        else try self.spans(h, value.spans, body, reference);
        if (value.table) |tab| try self.table(h, tab, body, reference);
    }
    fn entry(h: *Harness, entry_value: encoder.presentation_types.Entry) !PoemObserved {
        var observed: PoemObserved = .{};
        try observed.spans(h, entry_value.preamble_spans, true, false);
        for (entry_value.sections) |section| for (section.blocks) |child| try observed.block(h, child, true, false);
        for (entry_value.references) |reference| {
            if (reference.blocks) |blocks| {
                for (blocks) |child| try observed.block(h, child, false, true);
            } else try observed.spans(h, reference.spans, false, true);
        }
        // Display title is independently inspected for orphan bytes by the
        // complete DPR2 payload check; it is not part of the body text oracle.
        return observed;
    }
};

fn checkReturnedNowikiRecord(h: *Harness, title: []const u8, entry_value: encoder.presentation_types.Entry) !void {
    const plain = std.mem.eql(u8, title, "NowikiReturnedPlain");
    const wrapped = std.mem.eql(u8, title, "NowikiReturnedWrapped");
    const explicit = std.mem.eql(u8, title, "NowikiReturnedExplicit");
    const pre = std.mem.eql(u8, title, "NowikiReturnedPre");
    const prefix = if (plain) returned_nowiki_plain else if (wrapped) returned_nowiki_wrapped else if (explicit) returned_nowiki_explicit else if (pre) returned_nowiki_pre else return;
    const expected = try std.fmt.allocPrint(h.a, "{s}after", .{prefix});
    const Check = struct {
        expected: []const u8,
        prefix_len: usize,
        glyph_start: ?usize,
        bold: bool,
        code: bool,
        position: usize = 0,
        fn spans(self: *@This(), harness: *Harness, values: []const encoder.presentation_types.Span) !void {
            for (values) |span| {
                if (span.target.len != 0) try harness.require(self.position >= self.prefix_len and span.kind == .link and std.mem.eql(u8, span.target, "cat"), "returned nowiki never activates literal or empty-span navigation");
                for ([_][]const u8{ span.text, span.trail }) |part| for (part) |byte| {
                    try harness.require(self.position < self.expected.len and self.expected[self.position] == byte, "returned nowiki retains exact text, entities, LF and tab policy");
                    const literal = self.position < self.prefix_len;
                    const glyph = if (self.glyph_start) |start| self.position >= start and self.position < start + returned_nowiki_glyphs.len else false;
                    try harness.require(span.kind == (if (literal) encoder.presentation_types.InlineKind.text else encoder.presentation_types.InlineKind.link), "returned nowiki typed literal and external cat kinds remain exact");
                    try harness.require(std.mem.eql(u8, span.target, if (literal) "" else "cat"), "returned nowiki literal targets stay empty and following cat stays navigable");
                    try harness.require(span.bold == (literal and self.bold) and span.code == (literal and self.code and !glyph), "returned nowiki inherits bold/code while rendered glyphs remain noncode");
                    try harness.require(!span.italic and !span.superscript and !span.subscript, "returned nowiki does not invent additional styles");
                    try harness.require(std.mem.eql(u8, span.language, if (glyph) "egy" else "") and std.mem.eql(u8, span.direction, if (glyph) "ltr" else "") and std.mem.eql(u8, span.classes, if (glyph) "Egyp" else ""), "returned owned hiero keeps exact language font and direction without styling adjacent literals");
                    self.position += 1;
                };
            }
        }
    };
    var check: Check = .{
        .expected = expected,
        .prefix_len = prefix.len,
        .glyph_start = if (wrapped or explicit) std.mem.indexOf(u8, prefix, returned_nowiki_glyphs) else null,
        .bold = plain,
        .code = wrapped or pre,
    };
    try check.spans(h, entry_value.preamble_spans);
    for (entry_value.sections) |section| for (section.blocks) |block| {
        try h.require(block.table == null and (block.kind == .paragraph or block.kind == .preformatted), "returned nowiki preserves body structure without activating literal markup");
        try check.spans(h, block.spans);
    };
    try h.require(check.position == expected.len and entry_value.references.len == 0 and entry_value.media.len == 0, "returned nowiki complete literal and following action survive actual published DPR2");
}

fn readPoemRecord(h: *Harness, root: []const u8, heading: []const u8, title: []const u8) !struct { payload: []const u8, stored: encoder.presentation_types.Stored } {
    const path = try encoder.blob_builder.languageBlobPathAlloc(h.a, root, heading);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(h.io, path, h.a, .limited(2 * 1024 * 1024));
    const blob = try encoder.blob_format.inspect(bytes);
    var index = try blob.buildTrustedIndexAlloc(h.a);
    defer index.deinit(h.a);
    const record = (try index.find(title)) orelse return error.MissingPoemFixture;
    // Only this exact fixture deliberately authors the private-prefix spelling.
    // Its typed text and marked/ordinary break oracle below distinguishes literal
    // source bytes from leaked or reactivated generated instructions.
    if (!std.mem.eql(u8, title, "PoemAuthoredTokenCollision")) try h.require(std.mem.indexOf(u8, record.payload, "\x7fWDPOEM:") == null, "no private Poem token survives in any DPR2 field");
    try h.require(std.mem.indexOf(u8, record.payload, "wikidict.poem-phase.v1") == null, "build-time phase metadata is not shipped in DPR2");
    return .{ .payload = record.payload, .stored = try encoder.presentation_codec.decodeAlloc(h.a, record.payload, record.title, .language, try blob.languageMetadata()) };
}
fn rejectPoemRecordMetadata(h: *Harness, parent: []const u8, name: []const u8, source_value: []const u8, title_value: ?[]const u8, metadata: ?[]const u8, expected: anyerror) !void {
    const root = try std.fs.path.join(h.a, &.{ parent, name });
    var writer = try encoder.blob_builder.Writer.init(h.io, h.a, root);
    defer writer.deinit();
    writer.language_codes = .{ .get_fn = poemFixtureLanguage };
    writer.addExpandedPageWithReasonsAndPoem(h.a, .{ .id = 0, .kind = .language }, "InvalidPoem", source_value, source_value, title_value, &.{}, metadata) catch |err| {
        try h.require(err == expected, name);
        try h.require(writer.stats.language_records == 0 and writer.stats.fallback_pages == 0, "invalid phase fails before any compiled record or fallback publication");
        h.checks += 1;
        return;
    };
    return error.InvalidPoemMetadataWasAccepted;
}
// The returned template markup passes through the real native worker, normal
// page-slot publication and saved-reply replay already exercised by this probe.
const layout_grid_cases = [_]struct { title: []const u8, prefix: []const u8, tail: []const u8 = "", protected: bool = false }{
    .{ .title = "LayoutGrid", .prefix = "|-\n|" },
    .{ .title = "LayoutHeader", .prefix = "|-\n!" },
    .{ .title = "LayoutColspan", .prefix = "|-\n| colspan=2 |" },
    .{ .title = "LayoutRowspan", .prefix = "|-\n| rowspan=2 |" },
    .{ .title = "LayoutZeroColspan", .prefix = "|-\n| colspan=0 |" },
    .{ .title = "LayoutZeroRowspan", .prefix = "|-\n| rowspan=0 |" },
    .{ .title = "LayoutMultiCell", .prefix = "|-\n|", .tail = "\n| other-cell" },
    .{ .title = "LayoutMultiRow", .prefix = "|-\n|", .tail = "\n|-\n| other-row" },
    .{ .title = "LayoutProtected", .prefix = "|-\n|", .protected = true },
};
const native_layout_grid = "{| class=\"inflection-table\"\n|+ [[grid-caption|grid-caption]]\n|-\n! colspan=2 | [[header|header]]\n|-\n| rowspan=2 | [[left|left]]\n| [[one|one]]\n|-\n| [[two|two]]\n|}\n";
fn layoutGridSource(a: std.mem.Allocator, case: @TypeOf(layout_grid_cases[0])) ![]const u8 {
    const grid = if (case.protected) "<nowiki>" ++ native_layout_grid ++ "[[ghost]]</nowiki>\n" else native_layout_grid;
    return std.fmt.allocPrint(a, "{{| width=\"40%\"\n{s}<div class=\"NavFrame\" lang=\"fr\" dir=\"rtl\">\n<div class=\"NavHead\">[[nav|nav-caption]]</div>\n[[before|before]]<ref>first-note [[ref-one]]</ref>[[File:Cat.jpg|thumb|image-caption]]\n<div class=\"NavContent\">\n{s}</div>\n[[after|after]]<ref>second-note [[ref-two]]</ref></div>{s}\n|}}[[suffix|suffix]]\n<references/>", .{ case.prefix, grid, case.tail });
}
fn layoutSpanText(h: *Harness, spans: []const encoder.presentation_types.Span) ![]const u8 {
    var value: std.ArrayList(u8) = .empty;
    for (spans) |span| {
        try value.appendSlice(h.a, span.text);
        try value.appendSlice(h.a, span.trail);
    }
    return value.toOwnedSlice(h.a);
}
fn checkLayoutGridRecord(h: *Harness, title: []const u8, value: encoder.presentation_types.Entry) !void {
    if (!std.mem.startsWith(u8, title, "Layout")) return;
    const positive = std.mem.eql(u8, title, "LayoutGrid");
    const protected = std.mem.eql(u8, title, "LayoutProtected");
    try h.require(value.sections.len == 1 and std.mem.eql(u8, value.sections[0].title, "English") and value.sections[0].level == 2, "native layout keeps its sole English owner and section level");
    var table_value: ?encoder.presentation_types.Table = null;
    var tables: usize = 0;
    var body: std.ArrayList(u8) = .empty;
    var ordinary: std.ArrayList(u8) = .empty;
    var marks = [_]usize{ 0, 0, 0, 0, 0, 0 };
    const targets = [_][]const u8{ "nav", "before", "after", "suffix", "#reference-1", "#reference-2" };
    const Observe = struct {
        fn spans(harness: *Harness, items: []const encoder.presentation_types.Span, all: *std.ArrayList(u8), counts: *[6]usize, wanted: []const []const u8) !void {
            for (items) |span| {
                try harness.require(!std.mem.eql(u8, span.target, "ghost"), "protected fake grid never invents a ghost action");
                for (wanted, 0..) |target, i| if (std.mem.eql(u8, span.target, target)) {
                    counts[i] += 1;
                };
                if (std.mem.eql(u8, span.target, "before") or std.mem.eql(u8, span.target, "after") or std.mem.eql(u8, span.target, "nav"))
                    try harness.require(std.mem.eql(u8, span.language, "fr") and std.mem.eql(u8, span.direction, "rtl"), "layout body actions retain authored inherited language/direction");
                if (std.mem.eql(u8, span.target, "suffix"))
                    try harness.require(span.language.len == 0 and span.direction.len == 0, "same-line close suffix restores outer language/direction");
                try all.appendSlice(harness.a, span.text);
                try all.appendSlice(harness.a, span.trail);
            }
        }
        fn figure(harness: *Harness, value_figure: encoder.presentation_types.Figure, all: *std.ArrayList(u8), counts: *[6]usize, wanted: []const []const u8) anyerror!void {
            const content = switch (value_figure.content) {
                .image => |image| image,
                .missing, .video => return error.MissingLayoutFigureImage,
            };
            const image = content.span.image orelse return error.MissingLayoutFigureImage;
            try harness.require(std.mem.eql(u8, image.file, "Cat.jpg") and image.width_px == 250 and image.height_px == null and
                value_figure.format == .thumbnail and content.sizing == .requested_fit,
                "native layout retains its controlled typed image and exact sizing policy");
            try spans(harness, &.{content.span}, all, counts, wanted);
            if (value_figure.caption_blocks) |blocks| {
                for (blocks) |child| try block(harness, child, all, counts, wanted);
            } else try spans(harness, value_figure.caption, all, counts, wanted);
        }
        fn flow(harness: *Harness, parts: []const encoder.presentation_types.FlowPart, all: *std.ArrayList(u8), counts: *[6]usize, wanted: []const []const u8) anyerror!void {
            for (parts) |part| switch (part.kind) {
                .@"inline" => try spans(harness, part.spans, all, counts, wanted),
                .figure => try figure(harness, part.figure orelse return error.MissingLayoutFlowFigure, all, counts, wanted),
                .scope => try flow(harness, (part.scope orelse return error.MissingLayoutFlowScope).parts, all, counts, wanted),
            };
        }
        fn block(harness: *Harness, value_block: encoder.presentation_types.Block, all: *std.ArrayList(u8), counts: *[6]usize, wanted: []const []const u8) anyerror!void {
            if (value_block.flow) |parts| try flow(harness, parts, all, counts, wanted) else if (value_block.figure) |value_figure|
                try figure(harness, value_figure, all, counts, wanted)
            else try spans(harness, value_block.spans, all, counts, wanted);
            if (value_block.table) |value_table| try table(harness, value_table, all, counts, wanted);
        }
        fn table(harness: *Harness, value_table: encoder.presentation_types.Table, all: *std.ArrayList(u8), counts: *[6]usize, wanted: []const []const u8) anyerror!void {
            if (value_table.caption_blocks) |blocks| {
                for (blocks) |child| try block(harness, child, all, counts, wanted);
            } else try spans(harness, value_table.caption, all, counts, wanted);
            for (value_table.rows) |row| for (row.cells) |cell| {
                if (cell.blocks) |ordered| {
                    for (ordered) |value_block| try block(harness, value_block, all, counts, wanted);
                } else {
                    try spans(harness, cell.spans, all, counts, wanted);
                    if (cell.nested_table) |nested| try table(harness, nested, all, counts, wanted);
                }
            };
        }
    };
    for (value.sections[0].blocks) |block| {
        try Observe.block(h, block, &body, &marks, &targets);
        if (block.table == null) {
            var ignored_marks = [_]usize{ 0, 0, 0, 0, 0, 0 };
            try Observe.block(h, block, &ordinary, &ignored_marks, &targets);
        }
        if (block.table) |table| {
            tables += 1;
            table_value = table;
        }
    }
    try h.require(tables == 1, "native wrapper publishes one actual grid or one retained ordinary outer table");
    for (marks) |count| try h.require(count == 1, "native layout caption/prefix/suffix and ordered reference actions occur exactly once");
    for ([_][]const u8{ "nav-caption", "before", "after", "suffix", "image-caption" }) |word|
        try h.require(std.mem.count(u8, body.items, word) == 1, "native layout visible text is not duplicated during shape admission");
    try h.require(value.references.len == 2 and value.references[0].number == 1 and value.references[1].number == 2, "native layout preserves exactly two distinct unnamed reference identities");
    for (value.references, 0..) |reference, i| {
        const expected = if (i == 0) "first-note ref-one" else "second-note ref-two";
        const action = if (i == 0) "ref-one" else "ref-two";
        var reference_text: std.ArrayList(u8) = .empty;
        var reference_marks = [_]usize{ 0, 0, 0, 0, 0, 0 };
        if (reference.blocks) |blocks| {
            for (blocks) |child| try Observe.block(h, child, &reference_text, &reference_marks, &.{action});
        } else try Observe.spans(h, reference.spans, &reference_text, &reference_marks, &.{action});
        try h.require(reference.name.len == 0 and std.mem.eql(u8, reference_text.items, expected), "native layout reference text and order survive DPR2 exactly once");
        try h.require(reference_marks[0] == 1, "native layout reference action remains bound to its own note");
    }
    const Images = struct {
        fn blocks(items: []const encoder.presentation_types.Block) usize {
            var total: usize = 0;
            for (items) |item| {
                if (item.flow) |parts| { total += flow(parts); } else if (item.figure) |fig| { total += figure(fig); }
                if (item.table) |tab| total += table(tab);
            }
            return total;
        }
        fn table(tab: encoder.presentation_types.Table) usize {
            var total: usize = 0;
            if (tab.caption_blocks) |caption| total += blocks(caption);
            for (tab.rows) |row| for (row.cells) |cell| {
                if (cell.blocks) |ordered| {
                    total += blocks(ordered);
                } else if (cell.nested_table) |nested| total += table(nested);
            };
            return total;
        }
        fn figure(fig: encoder.presentation_types.Figure) usize {
            return 1 + if (fig.caption_blocks) |caption| blocks(caption) else @as(usize, 0);
        }
        fn flow(parts: []const encoder.presentation_types.FlowPart) usize {
            var total: usize = 0;
            for (parts) |part| switch (part.kind) {
                .@"inline" => {},
                .figure => total += figure(part.figure.?),
                .scope => total += flow(part.scope.?.parts),
            };
            return total;
        }
    };
    try h.require(Images.blocks(value.sections[0].blocks) == 1, "native layout emits exactly one typed Figure occurrence, independent of catalog deduplication");
    try h.require(value.media.len == 1 and std.mem.eql(u8, value.media[0].file, "Cat.jpg") and std.mem.eql(u8, value.media[0].caption, "image-caption"), "native layout media catalog is registered once with its actual caption");
    const outer_table = table_value.?;
    if (positive) {
        try h.require(outer_table.rows.len == 1 and outer_table.rows[0].cells.len == 1, "attributed native wrapper retains its exact outer row and cell");
        const outer = outer_table.rows[0].cells[0];
        try h.require(!outer.header and outer.colspan == 1 and outer.rowspan == 1 and outer.spans.len == 0 and outer.nested_table == null, "attributed native wrapper keeps authoritative ordered cell content");
        const ordered = outer.blocks orelse return error.MissingLayoutCellBlocks;
        var inner: ?encoder.presentation_types.Table = null;
        var inner_index: usize = 0;
        var inner_count: usize = 0;
        for (ordered, 0..) |block, index| if (block.table) |nested| {
            inner = nested;
            inner_index = index;
            inner_count += 1;
        };
        try h.require(inner_count == 1, "native wrapper cell retains exactly one direct inner grid");
        var cell_ordinary: std.ArrayList(u8) = .empty;
        var nav_before = false;
        var before_before = false;
        var after_after = false;
        for (ordered, 0..) |block, index| {
            var local_marks = [_]usize{ 0, 0, 0, 0, 0, 0 };
            try Observe.block(h, block, &cell_ordinary, &local_marks, &targets);
            if (local_marks[0] != 0) nav_before = index < inner_index;
            if (local_marks[1] != 0) before_before = index < inner_index;
            if (local_marks[2] != 0) after_after = index > inner_index;
        }
        const table = inner.?;
        try h.require(table.rows.len == 3 and table.rows[0].cells.len == 1 and table.rows[1].cells.len == 2 and table.rows[2].cells.len == 1, "native inner grid retains exact header/rowspan row shape");
        const header = table.rows[0].cells[0];
        const left = table.rows[1].cells[0];
        try h.require(header.header and header.colspan == 2 and header.rowspan == 1 and !left.header and left.rowspan == 2 and left.colspan == 1, "native grid preserves numeric header/colspan/rowspan geometry");
        try h.require(std.mem.eql(u8, try layoutSpanText(h, table.caption), "grid-caption") and std.mem.eql(u8, try layoutSpanText(h, header.spans), "header") and std.mem.eql(u8, try layoutSpanText(h, left.spans), "left") and std.mem.eql(u8, try layoutSpanText(h, table.rows[1].cells[1].spans), "one") and std.mem.eql(u8, try layoutSpanText(h, table.rows[2].cells[0].spans), "two"), "native inner caption and individual cell content remain separate");
        for ([_][]const encoder.presentation_types.Span{ table.caption, header.spans, left.spans, table.rows[1].cells[1].spans, table.rows[2].cells[0].spans }, [_][]const u8{ "grid-caption", "header", "left", "one", "two" }) |spans, target| {
            var found: usize = 0;
            for (spans) |span| if (std.mem.eql(u8, span.target, target)) {
                found += 1;
            };
            try h.require(found == 1, "native inner cells retain their authored independent targets");
        }
        try h.require(std.mem.indexOf(u8, cell_ordinary.items, "nav-caption") != null and std.mem.indexOf(u8, cell_ordinary.items, "before") != null and std.mem.indexOf(u8, cell_ordinary.items, "after") != null and nav_before and before_before and after_after, "layout heading and prefix/suffix retain their ordered cell placement beside the inner grid");
        try h.require(std.mem.count(u8, ordinary.items, "suffix") == 1 and std.mem.indexOf(u8, cell_ordinary.items, "suffix") == null, "outer close suffix remains a root block outside the retained wrapper");
    } else {
        const table = outer_table;
        try h.require(table.caption.len == 0, "ineligible wrapper retains its normal outer table caption boundary");
        if (std.mem.eql(u8, title, "LayoutMultiRow")) {
            try h.require(table.rows.len == 2, "multiple outer rows are not discarded by grid promotion");
        } else {
            try h.require(table.rows.len == 1, "ineligible one-row outer wrapper is not replaced by its nested grid");
        }
        try h.require(table.rows[0].cells.len == (if (std.mem.eql(u8, title, "LayoutMultiCell")) @as(usize, 2) else 1), "multiple outer cells remain distinct");
        const cell = table.rows[0].cells[0];
        try h.require(cell.header == std.mem.eql(u8, title, "LayoutHeader"), "outer header semantics remain unchanged");
        if (std.mem.eql(u8, title, "LayoutColspan")) try h.require(cell.colspan == 2, "outer colspan is preserved on the normal path");
        if (std.mem.eql(u8, title, "LayoutRowspan")) try h.require(cell.rowspan == 2, "outer rowspan is preserved on the normal path");
        if (protected) try h.require(std.mem.indexOf(u8, body.items, "[[ghost]]") != null and std.mem.indexOf(u8, body.items, "{|") != null, "protected fake-grid syntax remains literal in its original outer cell");
    }
}

// Synthetic bundle-test authority only: Cat.jpg is a controlled 300x200
// JPEG with a 250px thumbnail request. These are not captured Wikimedia facts.
// Both the replay and ordinary CLI validate the same normal input roles.
const LayoutFigureFixture = struct {
    const sizing = @import("figure_sizing.zig");
    const core = "0470f6c99a6456a366635bf25a517a1f951de6f5";
    const site = @embedFile("testdata/layout-grid-figure/figure-siteinfo.raw.json");
    const projection = @embedFile("testdata/layout-grid-figure/figure-sizing.json");
    const raw = @embedFile("testdata/layout-grid-figure/figure-sizing.raw.json");
    const registration = @embedFile("testdata/layout-grid-figure/figure-sizing.site.json");
    fn install(h: *Harness, root: []const u8) !void {
        inline for (.{
            .{ "figure-siteinfo.raw.json", site },
            .{ "figure-sizing.json", projection },
            .{ "figure-sizing.raw.json", raw },
            .{ "figure-sizing.site.json", registration },
        }) |item| try std.Io.Dir.cwd().writeFile(h.io, .{
            .sub_path = try std.fs.path.join(h.a, &.{ root, item[0] }), .data = item[1],
        });
    }
};

fn poemPhaseProbe(h: *Harness, pipeline: []const u8, blob_builder: []const u8, verifier: []const u8, bin: []const u8, dir: []const u8) !void {
    const protocol = @import("bundle_protocol");
    const root = try std.fs.path.join(h.a, &.{ dir, "poem-phase-dictionary" });
    const replay_root = try std.fs.path.join(h.a, &.{ dir, "poem-phase-replayed" });
    const records = try std.fs.path.join(h.a, &.{ dir, "poem-phase-records" });
    try std.Io.Dir.cwd().createDirPath(h.io, records);
    const dump = try std.fs.path.join(h.a, &.{ dir, "poem-phase.xml" });
    const namespaces = try std.fs.path.join(h.a, &.{ dir, "poem-phase-namespaces.tsv" });
    const languages = try std.fs.path.join(h.a, &.{ dir, "poem-phase-languages.tsv" });
    const redirects = try std.fs.path.join(h.a, &.{ dir, "poem-phase-page-redirects.tsv" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = namespaces, .data = @import("namespace_registry").english_test_fixture });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = languages, .data = "# wikidict-language-registry-v2\n# content-language\ten\n# mediawiki\nen\tEnglish\ten\teng\nfr\tFrench\tfr\tfra\n# iso-639-3\n" });
    // The normal alias importer verifies page-id and XML target against this
    // fixture snapshot, just as the existing full pipeline fixture does.
    try std.Io.Dir.cwd().writeFile(h.io, .{
        .sub_path = redirects,
        .data = "# wikidict-page-redirects-v1\n# wiki\tenwiktionary\n# dump-date\t20261001\n# sql-sha256\t0000000000000000000000000000000000000000000000000000000000000000\n" ++
            "107\t0\t4d697373696e67506f656d546172676574\t\t\n# end\t1\n",
    });
    var pages: std.ArrayList(Page) = .empty;
    for (poem_phase_cases, 0..) |case, i| try pages.append(h.a, .{ .title = case.title, .ns = 0, .id = @intCast(i + 1), .body = try poemFixtureSource(h.a, case.body) });
    for (layout_grid_cases, 0..) |case, i| try pages.append(h.a, .{ .title = try std.fmt.allocPrint(h.a, "Template:{s}", .{case.title}), .ns = 10, .id = @intCast(110 + i), .body = try layoutGridSource(h.a, case) });
    try pages.appendSlice(h.a, &.{
        .{ .title = "Module:PhaseNowiki", .ns = 828, .id = 109, .body = returned_nowiki_module },
        .{ .title = "Template:PhaseLines", .ns = 10, .id = 101, .body = "A\n[[cat]]" },
        .{ .title = "Template:PhaseIndent", .ns = 10, .id = 102, .body = "::B" },
        .{ .title = "Template:PhaseSpaces", .ns = 10, .id = 103, .body = "  B" },
        .{ .title = "Template:PhaseProtected", .ns = 10, .id = 104, .body = "<nowiki>A\n::B __NOTOC__</nowiki>" },
        .{ .title = "Module:PhasePoem", .ns = 828, .id = 105, .body = "return {generated=function() return '<po'..'em>::[[cat]]\\nTail</poem>' end,explicit=function(frame) return frame:extensionTag('poem','::[[cat]]\\nTail') end,title_generated=function(frame) frame:callParserFunction('DISPLAYTITLE','<po'..'em>PoemReturnedTitle</poem>'); return 'Body' end,discarded_reference=function(frame) frame:extensionTag('poem','<ref name=x>hidden [[cat]]</ref>'); return 'Body <ref name=x/>' end}" },
        .{ .title = "Module:languages/canonical names", .ns = 828, .id = 106, .body = "return { [\"English\"] = \"en\", [\"French\"] = \"fr\" }" },
        .{ .title = "Module:PhasePoemWrapper", .ns = 828, .id = 108, .body = "return {run=function(frame) return frame:callParserFunction{name='#invoke',args={'PhasePoem','explicit'}} end}" },
        .{ .title = "PoemAlias", .ns = 0, .id = 107, .body = "#REDIRECT [[MissingPoemTarget]]\n{{#tag:poem|::[[cat]]}}", .redirect = "MissingPoemTarget" },
    });
    try writePages(h.io, h.a, dump, pages.items);
    _ = try h.run(&.{ pipeline, dump, root, "--namespace-registry-snapshot", namespaces, "--language-registry-snapshot", languages, "--page-redirects-snapshot", redirects, "--expander-only", "--now-unix", "1791072000", "--llvm-workers", "1" }, 0);
    const worker_root = try std.fs.path.join(h.a, &.{ root, ".bundle-expander" });
    const executable = try std.fs.path.join(h.a, &.{ worker_root, "dict-bundle-expander" });
    var replay = try encoder.blob_builder.Writer.init(h.io, h.a, replay_root);
    defer replay.deinit();
    // The constructed dump has no MediaWiki namespace page. The ordinary
    // indexed stylesheet loader independently proves this same absence.
    for (pages.items) |page| try h.require(page.ns != 8, "synthetic layout dump has no Common.css or imported style source");
    try LayoutFigureFixture.install(h, worker_root);
    var figure_namespaces = try @import("namespace_registry").Registry.init(h.a, @import("namespace_registry").english_test_fixture);
    defer figure_namespaces.deinit();
    try figure_namespaces.attachLanguageConversion(LayoutFigureFixture.site);
    var figure_sizing = try LayoutFigureFixture.sizing.Registry.init(h.a,
        LayoutFigureFixture.projection, LayoutFigureFixture.raw, LayoutFigureFixture.registration,
        &figure_namespaces, LayoutFigureFixture.core, LayoutFigureFixture.sizing.generator_sha256);
    defer figure_sizing.deinit();
    const codes: encoder.blob_builder.LanguageCodes = .{
        .get_fn = poemFixtureLanguage, .namespace_catalog = &figure_namespaces,
        .figure_sizing = .{ .ctx = &figure_sizing, .resolve_fn = LayoutFigureFixture.sizing.Registry.resolve,
            .source_context = .{ .namespace_sha256 = figure_namespaces.source_sha256,
                .defaults = figure_namespaces.figure_source_defaults orelse return error.MissingLayoutFigureDefaults,
                .stylesheet_absence = .indexed_common_css_absent } },
    };
    try h.require((try LayoutFigureFixture.sizing.Registry.resolve(&figure_sizing, h.a, "Cat.jpg", .thumbnail, 250, null)) == .requested_fit,
        "controlled Cat thumbnail tuple is admitted by the normal sizing registry");
    try h.require((try LayoutFigureFixture.sizing.Registry.resolve(&figure_sizing, h.a, "Other.jpg", .thumbnail, 250, null)) == null and
        (try LayoutFigureFixture.sizing.Registry.resolve(&figure_sizing, h.a, "Cat.jpg", .thumbnail, 251, null)) == null,
        "controlled layout authority rejects unrelated files and widths");
    replay.language_codes = codes;
    var first_source: ?[]const u8 = null;
    var first_title: ?[]const u8 = null;
    var first_metadata: ?[]const u8 = null;
    {
        var worker = expander.Worker.init(h.io, worker_root, executable, dump);
        defer worker.deinit();
        worker.now_unix = 1791072000;
        for (poem_phase_cases, 0..) |case, i| {
            const raw = pages.items[i].body;
            const previous_generation = worker.generation;
            if (std.mem.eql(u8, case.title, "PoemPlainControl")) {
                try h.require(previous_generation != 0 and worker.child != null, "error-reset control reuses the actual native worker");
                const failing_source = "==English==\n<poem>allocated before failure</poem>{{#tag:1InvalidPoemReset|x}}";
                try std.testing.expectError(error.ExpansionFailed, worker.expand(h.a, i, try fixturePageIdentity(h.io, h.a, worker.root, i, case.title), case.title, failing_source));
                const failure = worker.last_failure orelse return error.MissingPoemFailure;
                try h.require(std.mem.eql(u8, failure.stage, "expand") and std.mem.eql(u8, failure.error_name, "UnsupportedExtensionTag"), "native expansion reports its genuine post-Poem error rather than a synthetic successful fallback");
                try h.require(worker.child != null and worker.generation == previous_generation, "recoverable expansion error keeps the same native worker process");
            }
            const expanded = (try worker.expand(h.a, i, try fixturePageIdentity(h.io, h.a, worker.root, i, case.title), case.title, raw)) orelse return error.UnexpectedSkip;
            if (std.mem.eql(u8, case.title, "PoemPlainControl")) try h.require(worker.last_failure == null and worker.generation == previous_generation, "ordinary next request clears error and Poem page state without a worker restart");
            try h.require(!expanded.unsupported_parser_function, "Poem fixture uses supported native functions");
            var encoded: std.Io.Writer.Allocating = .init(h.a);
            defer encoded.deinit();
            // Fixture codec stamp, not an observation of the native worker CPU.
            const fixture_cpu_ns: u64 = 123_456_789;
            try protocol.writeTimedReply(&encoded.writer, fixture_cpu_ns, .{ .output = .{
                .output = expanded.source,
                .display_title = expanded.display_title orelse "",
                .unsupported_parser_function = expanded.unsupported_parser_function,
                .poem_metadata = expanded.poem_metadata,
            } });
            const record_path = try std.fmt.allocPrint(h.a, "{s}/{s}.reply", .{ records, case.title });
            try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = record_path, .data = encoded.written() });
            const saved = try std.Io.Dir.cwd().readFileAlloc(h.io, record_path, h.a, .limited(protocol.max_frame_bytes + 4));
            try h.require(saved.len >= 14 and saved[4] == 0x85 and std.mem.readInt(u32, saved[0..4], .little) == saved.len - 4, "saved success record retains exact CPU-envelope framing");
            const timed_reply = try protocol.decodeTimedReply(saved[4..]);
            try h.require(timed_reply.cpu_ns == fixture_cpu_ns, "saved native reply retains its explicit fixture CPU stamp");
            const reply = timed_reply.reply;
            if (reply != .output) return error.UnexpectedPoemReply;
            const output = reply.output;
            try h.require(std.mem.eql(u8, output.output, expanded.source) and std.mem.eql(u8, output.display_title, expanded.display_title orelse ""), "saved native output/title round-trip exactly");
            if (std.mem.startsWith(u8, case.title, "NowikiReturned") and !std.mem.eql(u8, case.title, "NowikiReturnedExplicit")) try h.require(expanded.poem_metadata != null, "direct returned nowiki carries authenticated literal metadata");
            if (expanded.poem_metadata) |metadata| {
                try h.require(saved[5] == 4 and output.poem_metadata != null and std.mem.eql(u8, metadata, output.poem_metadata.?), "optional phase bytes survive saved kind4 payload inside the CPU envelope");
                const parsed = try std.json.parseFromSlice(std.json.Value, h.a, metadata, .{});
                defer parsed.deinit();
                const object = parsed.value.object;
                try h.require(std.mem.eql(u8, object.get("schema").?.string, "wikidict.poem-phase.v1") and object.get("handled").?.bool, "worker emits the current handled phase schema");
                if (case.empty_phase) try h.require(object.get("items").?.array.items.len == 0 and std.mem.indexOf(u8, output.output, "&lt;poem>") != null and std.mem.indexOf(u8, output.output, "&lt;/poem>") != null and std.mem.indexOf(u8, output.output, "&amp;lt;poem>") == null, "zero-hook generated tag persists an explicit handled-empty phase");
                if (std.mem.eql(u8, case.title, "PoemTitleOnly")) try h.require(std.mem.indexOf(u8, output.output, "\x7fWDPOEM:") == null and std.mem.indexOf(u8, output.display_title, "\x7fWDPOEM:") != null, "display-title-only phase is not inferred from normal output tokens");
                if (std.mem.eql(u8, case.title, "PoemReturnedTitle")) try h.require(object.get("items").?.array.items.len == 0 and std.mem.eql(u8, output.display_title, "&lt;poem>PoemReturnedTitle&lt;/poem>") and std.mem.indexOf(u8, output.output, "WDPOEM:") == null, "direct Lua DISPLAYTITLE return is escaped exactly once and persists handled-empty even without body tokens");
                if (std.mem.eql(u8, case.title, "PoemDiscardedReference")) try h.require(object.get("items").?.array.items.len != 0 and std.mem.indexOf(u8, output.output, "WDPOEM:") == null, "discarded extensionTag result leaves authenticated unused items but no emitted scope");
                if (std.mem.eql(u8, case.title, "PoemAuthoredTokenCollision")) {
                    const items = object.get("items").?.array.items;
                    try h.require(items.len != 0 and std.mem.eql(u8, items[0].object.get("kind").?.string, "br") and std.mem.eql(u8, items[0].object.get("token").?.string, poem_collision_token), "authored bytes exactly collide with an earlier genuine generated break token");
                }
                if (first_metadata == null) {
                    first_source = output.output;
                    first_title = if (output.display_title.len == 0) null else output.display_title;
                    first_metadata = output.poem_metadata;
                }
            } else {
                try h.require((std.mem.eql(u8, case.title, "PoemPlainControl") or std.mem.eql(u8, case.title, "NowikiReturnedExplicit") or std.mem.startsWith(u8, case.title, "Layout")) and saved[5] == 0 and output.poem_metadata == null, "ordinary no-Poem expansion retains the success0 payload inside the CPU envelope");
            }
            try replay.addExpandedPageWithReasonsAndPoem(h.a, .{ .id = 0, .kind = .language }, case.title, output.output, raw, if (output.display_title.len == 0) null else output.display_title, &.{}, output.poem_metadata);
        }
    }
    _ = try replay.finish(codes);
    // The same prepared native worker now flows through the real ExpansionSlot
    // consumer, including its page arena lifetime; this is not a replay shim.
    _ = try h.run(&.{ blob_builder, dump, root, "--expander-root", worker_root, "--workers", "1", "--expansion-timeout-ms", "60000", "--now-unix", "1791072000" }, 0);
    try std.Io.Dir.cwd().deleteTree(h.io, worker_root);
    try std.Io.Dir.cwd().deleteFile(h.io, try std.fs.path.join(h.a, &.{ root, ".incomplete" }));
    _ = try h.run(&.{ verifier, root }, 0);
    _ = try h.run(&.{ verifier, replay_root }, 0);
    for (poem_phase_cases) |case| {
        const normal = try readPoemRecord(h, root, "English", case.title);
        const saved = try readPoemRecord(h, replay_root, "English", case.title);
        try h.require(std.mem.eql(u8, normal.payload, saved.payload), "saved success record and normal page-slot path publish identical DPR2");
        const seen = try PoemObserved.entry(h, normal.stored.entry);
        try checkReturnedNowikiRecord(h, case.title, normal.stored.entry);
        try checkLayoutGridRecord(h, case.title, normal.stored.entry);
        if (case.breaks) |count| try h.require(seen.breaks == count, case.title);
        if (case.text) |expected| try h.require(std.mem.eql(u8, expected, seen.text.items), case.title);
        if (case.indent2) |wanted| try h.require((seen.indent2 != 0) == wanted, case.title);
        if (case.no_poem) try h.require(seen.marked == 0, case.title);
        if (std.mem.eql(u8, case.title, "PoemAuthoredTokenCollision")) try h.require(seen.ordinary_body_breaks == 1 and std.mem.count(u8, seen.text.items, poem_collision_token) == 1, "literal authored token remains visible exactly once beside one real marked break and the ordinary container boundary");
        if (std.mem.indexOf(u8, case.title, "Lines") != null) try h.require(seen.cat_links == 1, "both phase orders retain exact cat navigation");
        if (std.mem.eql(u8, case.title, "PoemGeneratedTag") or std.mem.eql(u8, case.title, "PoemGeneratedTagInside")) {
            try h.require(std.mem.indexOf(u8, seen.text.items, "<poem>") != null and std.mem.indexOf(u8, seen.text.items, "</poem>") != null and seen.cat_links == 1, "zero-hook returned tags remain visible literal text while their lexical link body stays active");
            if (std.mem.eql(u8, case.title, "PoemGeneratedTagInside")) try h.require(seen.marked_end, "returned closing Poem tag does not terminate its genuine prepared outer scope");
        }
        if (std.mem.eql(u8, case.title, "PoemReference")) try h.require(seen.reference_cat_links == 1, "deferred reference uses the same registered phase context");
        if (std.mem.eql(u8, case.title, "PoemForwardReference") or std.mem.eql(u8, case.title, "PoemFirstReference")) {
            try h.require(normal.stored.entry.references.len == 1, "forward reference and opaque Poem definition publish one same-owner reference");
            const reference = normal.stored.entry.references[0];
            try h.require(std.mem.eql(u8, reference.name, "x"), "forward reference resolves its actual named definition");
            var reference_seen: PoemObserved = .{};
            try reference_seen.spans(h, reference.spans, true, true);
            const expected_reference = if (std.mem.eql(u8, case.title, "PoemFirstReference")) "FIRST cat" else "note cat";
            try h.require(std.mem.eql(u8, reference_seen.text.items, expected_reference) and reference_seen.reference_cat_links == 1, "emitted Poem definition retains exact forward resolution and first-definition precedence over a later ordinary definition");
        }
        if (std.mem.eql(u8, case.title, "PoemDiscardedReference")) {
            try h.require(normal.stored.entry.references.len == 1, "discarded opaque definition does not publish an additional reference");
            const reference = normal.stored.entry.references[0];
            try h.require(std.mem.eql(u8, reference.name, "x"), "only the emitted unresolved reference is retained");
            var reference_seen: PoemObserved = .{};
            try reference_seen.spans(h, reference.spans, true, true);
            try h.require(std.mem.eql(u8, reference_seen.text.items, "Reference text unavailable") and seen.cat_links == 0 and std.mem.indexOf(u8, normal.payload, "hidden") == null, "unused authenticated Poem items cannot resolve a visible reference or leak their body and navigation");
        }
        if (std.mem.eql(u8, case.title, "PoemInvalidProtectedOpener")) try h.require(std.mem.indexOf(u8, seen.text.items, "<nowiki/ >") != null and std.mem.indexOf(u8, seen.text.items, "</nowiki>") != null and seen.cat_links == 1, "invalid protected opener remains visible while its template expands without retroactive Poem formatting");
        if (std.mem.indexOf(u8, case.title, "TemplateProtected") != null) try h.require(std.mem.indexOf(u8, seen.text.items, "__NOTOC__") != null, "generated protected control text remains literal");
    }
    const self_closing = try readPoemRecord(h, root, "English", "PoemSelfClosingBoundary");
    const paired_empty = try readPoemRecord(h, root, "English", "PoemPairedEmptyBoundary");
    var self_entry = self_closing.stored.entry;
    var paired_entry = paired_empty.stored.entry;
    self_entry.title = "PoemEmptyBoundary";
    paired_entry.title = "PoemEmptyBoundary";
    const self_json = try std.json.Stringify.valueAlloc(h.a, self_entry, .{});
    const paired_json = try std.json.Stringify.valueAlloc(h.a, paired_entry, .{});
    try h.require(std.mem.eql(u8, self_json, paired_json), "selfclosing and paired empty Poem retain identical typed boundaries between lexical text");

    const french = try readPoemRecord(h, root, "French", "PoemOwners");
    const french_saved = try readPoemRecord(h, replay_root, "French", "PoemOwners");
    try h.require(std.mem.eql(u8, french.payload, french_saved.payload), "replayed full-page phase survives owner regrouping");
    const french_seen = try PoemObserved.entry(h, french.stored.entry);
    try h.require(french_seen.indent2 != 0 and std.mem.indexOf(u8, french_seen.text.items, "French verse") != null and std.mem.indexOf(u8, french_seen.text.items, "English verse") == null, "owner fragments tolerate unused registered items without leaking another owner body");

    const alias_export = try h.run(&.{ bin, "export", "PoemAlias", "--root", root }, 0);
    const alias_json = try std.json.parseFromSlice(std.json.Value, h.a, alias_export, .{});
    defer alias_json.deinit();
    try h.require(hasSemanticLink(alias_json.value, "cat", "cat") and std.mem.indexOf(u8, alias_export, "wikidict-poem-indent-2") != null, "actual alias-tail page-slot consumer preserves its registered Poem body and navigation");
    try h.require(std.mem.indexOf(u8, alias_export, "WDPOEM:") == null and std.mem.indexOf(u8, alias_export, "wikidict.poem-phase.v1") == null, "alias export contains only compiled presentation");

    const phase = first_metadata orelse return error.MissingPoemMetadata;
    const expanded_source = first_source.?;
    try rejectPoemRecordMetadata(h, records, "missing-private-phase", expanded_source, first_title, null, error.OrphanPoemMarker);
    try rejectPoemRecordMetadata(h, records, "missing-generated-phase", "==English==\n<poem>raw</poem>", null, null, error.MissingPoemMetadata);
    const duplicate_handled = try std.fmt.allocPrint(h.a, "{{\"handled\":true,{s}", .{phase[1..]});
    try rejectPoemRecordMetadata(h, records, "duplicate-phase-field", expanded_source, first_title, duplicate_handled, error.InvalidPoemMetadata);
    const schema_at = std.mem.indexOf(u8, phase, "wikidict.poem-phase.v1") orelse return error.InvalidPoemMetadata;
    const wrong_version = try std.fmt.allocPrint(h.a, "{s}wikidict.poem-phase.v999{s}", .{ phase[0..schema_at], phase[schema_at + "wikidict.poem-phase.v1".len ..] });
    try rejectPoemRecordMetadata(h, records, "unknown-phase-version", expanded_source, first_title, wrong_version, error.InvalidPoemMetadata);
    const unknown_field = try std.fmt.allocPrint(h.a, "{{\"unrecognized\":1,{s}", .{phase[1..]});
    try rejectPoemRecordMetadata(h, records, "unknown-phase-field", expanded_source, first_title, unknown_field, error.InvalidPoemMetadata);
    try rejectPoemRecordMetadata(h, records, "truncated-phase-json", expanded_source, first_title, phase[0 .. phase.len - 1], error.InvalidPoemMetadata);
    try rejectPoemRecordMetadata(h, records, "changed-output-hash", try std.fmt.allocPrint(h.a, "{s}changed", .{expanded_source}), first_title, phase, error.InvalidPoemMetadata);
    try rejectPoemRecordMetadata(h, records, "changed-title-hash", expanded_source, "Changed title", phase, error.InvalidPoemMetadata);
    // A real registered token copied twice in the metadata is ambiguous even
    // though its bytes and output/title hashes are otherwise authentic.
    var parsed_phase = try std.json.parseFromSlice(std.json.Value, h.a, phase, .{});
    defer parsed_phase.deinit();
    const items = parsed_phase.value.object.getPtr("items").?;
    if (items.array.items.len == 0) return error.MissingPoemFixtureItems;
    var literal_tampered = false;
    for (items.array.items) |*item| {
        if (!std.mem.eql(u8, item.object.get("kind").?.string, "literal")) continue;
        const body = item.object.getPtr("body") orelse continue;
        const original_body = body.*;
        body.* = .{ .string = "changed literal body" };
        const changed_body = try std.json.Stringify.valueAlloc(h.a, parsed_phase.value, .{});
        body.* = original_body;
        try rejectPoemRecordMetadata(h, records, "changed-literal-token-body-hash", expanded_source, first_title, changed_body, error.InvalidPoemMetadata);
        literal_tampered = true;
        break;
    }
    try h.require(literal_tampered, "actual opaque native Poem record contains a hashed literal body");
    try items.array.append(items.array.items[0]);
    const duplicate_token = try std.json.Stringify.valueAlloc(h.a, parsed_phase.value, .{});
    try rejectPoemRecordMetadata(h, records, "duplicate-phase-token", expanded_source, first_title, duplicate_token, error.InvalidPoemMetadata);
    h.checks += poem_phase_cases.len;
}

// Synthetic interoperability fixture: verbatim abbreviation contexts from
// enwiktionary acupuncture, page 51086 revision 92130836. Compact labels and
// authored glossary targets are retained; this is not a corpus acceptance test.
fn abbreviationInteropProbe(h: *Harness, verifier: []const u8, bin: []const u8, dir: []const u8) !void {
    const root = try std.fs.path.join(h.a, &.{ dir, "abbreviation-interop" });
    const title = "Acupuncture abbreviation sample";
    const control = "Legacy format abbreviation control";
    const fixture_source = "==English==\n===Abbreviations===\n[[Appendix:Glossary#derived terms|<abbr title=\"derived terms\">der.</abbr>]] <abbr class=\"etytree-unc\" title=\"uncertain\">?</abbr> [[Appendix:Glossary#learned borrowing|<abbr title=\"learned borrowing\">lbor.</abbr>]] <span class=\"gender\"><abbr title=\"feminine gender\">f</abbr></span> <span class=\"gender\"><abbr title=\"common gender\">c</abbr></span> <span class=\"gender\"><abbr title=\"masculine gender\">m</abbr></span> <span class=\"gender\"><abbr title=\"neuter gender\">n</abbr></span>\n";
    const plain = "==English==\n===Noun===\n# Plain [[cat|control]].\n";
    var writer = try encoder.blob_builder.Writer.init(h.io, h.a, root);
    defer writer.deinit();
    const codes: encoder.blob_builder.LanguageCodes = .{ .get_fn = poemFixtureLanguage };
    writer.language_codes = codes;
    try writer.addExpandedPage(h.a, .{ .id = 0, .kind = .language }, title, fixture_source, fixture_source, null);
    try writer.addExpandedPage(h.a, .{ .id = 0, .kind = .language }, control, plain, plain, null);
    _ = try writer.finish(codes);
    _ = try verifyFixture(h, verifier, root, null);
    const annotated = try readPoemRecord(h, root, "English", title);
    const legacy = try readPoemRecord(h, root, "English", control);
    try h.require(std.mem.startsWith(u8, annotated.payload, "DPR5") and std.mem.startsWith(u8, legacy.payload, "DPR5"), "normal Writer preserves heading anchors in DPR5 with and without explanations");
    const labels = [_][]const u8{ "der.", "?", "lbor.", "f", "c", "m", "n" };
    const explanations = [_][]const u8{ "derived terms", "uncertain", "learned borrowing", "feminine gender", "common gender", "masculine gender", "neuter gender" };
    var seen: [7]std.ArrayList(u8) = @splat(.empty);
    var compact: std.ArrayList(u8) = .empty;
    var links: usize = 0;
    for (annotated.stored.entry.sections) |section| for (section.blocks) |block| {
        try h.require(block.table == null, "abbreviation sample stays a compact paragraph");
        for (block.spans) |span| {
            try compact.appendSlice(h.a, span.text);
            try compact.appendSlice(h.a, span.trail);
            if (span.explanation.len != 0) {
                var found = false;
                for (explanations, 0..) |explanation, i| if (std.mem.eql(u8, span.explanation, explanation)) {
                    try seen[i].appendSlice(h.a, span.text);
                    try seen[i].appendSlice(h.a, span.trail);
                    found = true;
                };
                try h.require(found, "only captured authored explanations are emitted");
            }
            if (span.kind == .link) {
                try h.require(std.mem.eql(u8, span.target, "Appendix:Glossary#derived terms") or std.mem.eql(u8, span.target, "Appendix:Glossary#learned borrowing"), "captured glossary actions retain exact targets");
                links += 1;
            }
        }
    };
    try h.require(std.mem.eql(u8, compact.items, "der. ? lbor. f c m n") and links == 2, "all seven compact labels and both glossary actions survive native publication");
    for (labels, 0..) |label, i| try h.require(std.mem.eql(u8, seen[i].items, label), "each explanation annotates its complete compact label only");
    for ([_][]const u8{ title, control }, 0..) |word, i| {
        const exported = try h.run(&.{ bin, "export", word, "--root", root, "--language", "English" }, 0);
        try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = try std.fs.path.join(h.a, &.{ root, if (i == 0) "annotated.export.json" else "legacy.export.json" }), .data = exported });
        var parsed = try std.json.parseFromSlice(std.json.Value, h.a, exported, .{});
        defer parsed.deinit();
        const entries = parsed.value.object.get("entries") orelse return error.MissingInteropEntries;
        try h.require(entries == .array and entries.array.items.len == 1, "normal JSON exports exactly one requested English record");
        const entry_json = try std.json.Stringify.valueAlloc(h.a, entries.array.items[0], .{});
        var decoded_json = try std.json.parseFromSlice(encoder.presentation_types.Entry, h.a, entry_json, .{});
        defer decoded_json.deinit();
        const expected_entry = if (i == 0) annotated.stored.entry else legacy.stored.entry;
        try std.testing.expectEqualDeep(expected_entry, decoded_json.value);
        try h.require(std.mem.eql(u8, decoded_json.value.title, word), "exported title, complete span fields, explanations and navigation equal the native record");
    }
    h.checks += 1;
}

// A real ordinary-template chain and normal native worker transport distinguish
// generated dependencies from byte-identical authored and unknown Lua text.
fn missingDependencyOccurrenceProbe(h: *Harness, pipeline: []const u8, verifier: []const u8, dir: []const u8) !void {
    const root = try std.fs.path.join(h.a, &.{ dir, "missing-dependency-occurrences" });
    const dump = try std.fs.path.join(h.a, &.{ dir, "missing-dependency-occurrences.xml" });
    const namespaces = try std.fs.path.join(h.a, &.{ dir, "missing-dependency-namespaces.tsv" });
    const languages = try std.fs.path.join(h.a, &.{ dir, "missing-dependency-languages.tsv" });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = namespaces, .data = @import("namespace_registry").english_test_fixture });
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = languages, .data = "# wikidict-language-registry-v2\n# content-language\ten\n# mediawiki\nen\tEnglish\ten\teng\n# iso-639-3\n" });
    const before = "==English==\nBefore <span lang=\"la\" class=\"tr\">''[[";
    const after = ":ferre|'''ferre''']]s''</span> After\n";
    const pages = [_]Page{
        .{ .title = "GeneratedMissingTarget", .ns = 0, .id = 1, .body = before ++ "{{ProvenanceOuter}}" ++ after },
        .{ .title = "AuthoredMissingCounterpart", .ns = 0, .id = 2, .body = before ++ "[[:Template:language]]" ++ after },
        .{ .title = "LuaUnknownCounterpart", .ns = 0, .id = 3, .body = before ++ "{{#invoke:ProvenanceUnknown|target}}" ++ after },
        .{ .title = "Template:ProvenanceOuter", .ns = 10, .id = 10, .body = "{{ProvenanceInner}}" },
        .{ .title = "Template:ProvenanceInner", .ns = 10, .id = 11, .body = "{{language|la}}" },
        .{ .title = "Module:ProvenanceUnknown", .ns = 828, .id = 12, .body = "return {target=function() return '[[:Template:language]]' end}" },
    };
    try writePages(h.io, h.a, dump, &pages);
    // This is a complete normal build, not an injected provenance manifest.
    // Native expansion, protocol, page-slot lifetime and Writer all participate.
    _ = try h.run(&.{ pipeline, dump, root, "--namespace-registry-snapshot", namespaces, "--language-registry-snapshot", languages, "--llvm-workers", "1", "--now-unix", "1791072000" }, 0);
    _ = try h.run(&.{ verifier, root }, 0);
    const generated = try readPoemRecord(h, root, "English", "GeneratedMissingTarget");
    const authored = try readPoemRecord(h, root, "English", "AuthoredMissingCounterpart");
    const unknown = try readPoemRecord(h, root, "English", "LuaUnknownCounterpart");
    const Observed = struct {
        text: std.ArrayList(u8) = .empty,
        actions: usize = 0,
        styled_label: bool = false,
        fn collect(self: *@This(), harness: *Harness, entry_value: encoder.presentation_types.Entry) !void {
            try harness.require(entry_value.references.len == 0 and entry_value.media.len == 0 and entry_value.preamble_spans.len == 0, "missing-target fixture has no hidden reference/media/preamble payload");
            for (entry_value.sections) |section| for (section.blocks) |block_value| {
                try harness.require(block_value.table == null, "missing-target fixture has no unexamined table body");
                for (block_value.spans) |value| {
                    try self.text.appendSlice(harness.a, value.text);
                    if (value.kind == .link) self.actions += 1;
                    if (std.mem.eql(u8, value.text, "ferre") and value.bold and value.italic and std.mem.eql(u8, value.language, "la") and poemHasClass(value.classes, "tr")) self.styled_label = true;
                }
            };
        }
    };
    var generated_seen: Observed = .{};
    var authored_seen: Observed = .{};
    var unknown_seen: Observed = .{};
    try generated_seen.collect(h, generated.stored.entry);
    try authored_seen.collect(h, authored.stored.entry);
    try unknown_seen.collect(h, unknown.stored.entry);
    try h.require(std.mem.eql(u8, generated_seen.text.items, "Before ferres [missing template] After"), "ordinary-template dependency preserves meaningful outer label, consumed trail and surroundings with one explicit diagnostic");
    try h.require(generated_seen.actions == 0 and generated_seen.styled_label, "strict decoded generated diagnostic has no fabricated action and retains bold italic language/transliteration label styles");
    try h.require(std.mem.indexOf(u8, authored_seen.text.items, "[missing template]") == null and std.mem.indexOf(u8, unknown_seen.text.items, "[missing template]") == null, "authored and unknown Lua text are not reclassified by redlink spelling");
    try std.testing.expectEqualDeep(authored.stored.entry.sections, unknown.stored.entry.sections);
    try h.require(authored_seen.actions != 0 and unknown_seen.actions == authored_seen.actions, "unproven counterparts retain their existing nested ordinary-link behavior rather than an invented clean label");
    // The semantic diagnostic must remain visible to publication quality
    // accounting as well as to the reader. Other source-error rows stay intact.
    const fallback_bytes = try std.Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ root, "fallback-pages.jsonl" }), h.a, .limited(4096));
    var fallback_lines = std.mem.tokenizeScalar(u8, fallback_bytes, '\n');
    var generated_rows: usize = 0;
    while (fallback_lines.next()) |line| {
        var parsed = try std.json.parseFromSlice(std.json.Value, h.a, line, .{});
        defer parsed.deinit();
        const row = parsed.value.object;
        if (!std.mem.eql(u8, row.get("title").?.string, "GeneratedMissingTarget")) continue;
        generated_rows += 1;
        var missing_template = false;
        var literal_markup = false;
        for (row.get("reasons").?.array.items) |reason| {
            missing_template = missing_template or std.mem.eql(u8, reason.string, "missing_template");
            literal_markup = literal_markup or std.mem.eql(u8, reason.string, "literal_markup");
        }
        try h.require(row.get("namespace").?.integer == 0 and missing_template and literal_markup, "generated missing-target nonaction output retains missing_template and literal_markup publication diagnostics");
    }
    try h.require(generated_rows == 1, "the generated source-error fixture remains one explicitly diagnosed published page");
    for ([_][]const u8{ generated.payload, authored.payload, unknown.payload }) |payload| {
        try h.require(std.mem.indexOf(u8, payload, "wikidict.missing-dependency-phase.v1") == null and std.mem.indexOf(u8, payload, "output_sha256") == null, "build-only occurrence metadata is absent from strict decoded published records");
    }
    h.checks += 3;
}


// Reuse the already-built ordinary plain native worker: no alternate parser,
// extra source fleet or new compiler invocation for this preservation probe.
fn emptyHeadingProvenanceProbe(h: *Harness, worker: *expander.Worker, parent: []const u8) !void {
    const prefix = "==English==\nBefore\n";
    const suffix = "\n# after\n===Noun===\n# last\n";
    const Case = struct { name: []const u8, raw: []const u8, expected: []const u8, empty_h3: bool = false };
    const cases = [_]Case{
        .{ .name = "CommentAdverb", .raw = prefix ++ "===<!--Adverb-->===" ++ suffix, .expected = prefix ++ "<h3></h3>" ++ suffix, .empty_h3 = true },
        .{ .name = "CommentUnknown", .raw = prefix ++ "===<!--Unknown-->===" ++ suffix, .expected = prefix ++ "<h3></h3>" ++ suffix, .empty_h3 = true },
        .{ .name = "CommentTrailing", .raw = prefix ++ "===<!--title-->=== <!--tail-->" ++ suffix, .expected = prefix ++ "<h3></h3>" ++ suffix, .empty_h3 = true },
        .{ .name = "SeveralComments", .raw = prefix ++ "=== <!--one--> <!--two--> ===" ++ suffix, .expected = prefix ++ "<h3></h3>" ++ suffix, .empty_h3 = true },
        .{ .name = "WhitespaceTitle", .raw = prefix ++ "=== \t ===" ++ suffix, .expected = prefix ++ "<h3></h3>" ++ suffix, .empty_h3 = true },
        .{ .name = "HtmlBaseline", .raw = prefix ++ "<h3></h3>" ++ suffix, .expected = prefix ++ "<h3></h3>" ++ suffix, .empty_h3 = true },
        .{ .name = "ProtectedComment", .raw = prefix ++ "<nowiki>===<!--Adverb-->===</nowiki>" ++ suffix, .expected = prefix ++ "<nowiki>===<!--Adverb-->===</nowiki>" ++ suffix },
        .{ .name = "DiscardedArgument", .raw = "{{#if:|\n===<!--discarded-->===\n|==English==\n# selected\n}}", .expected = "==English==\n# selected" },
        // Nested possible-h nodes receive no upstream heading-index marker.
        // After selection the six active equals therefore form H2 with title==.
        .{ .name = "SelectedArgument", .raw = "{{#if:1|==English==\n===<!--selected-->===\n# after|BAD}}", .expected = "==English==\n<h2>==</h2>\n# after" },
        .{ .name = "TableCell", .raw = "==English==\n{|\n|-\n|\n===<!--cell-->===\ncell\n|}", .expected = "==English==\n{|\n|-\n|\n<h3></h3>\ncell\n|}" },
        .{ .name = "AdjacentLines", .raw = "==English==\nfirst\n<!--hidden-->\nsecond", .expected = "==English==\nfirst\nsecond" },
        .{ .name = "PureEqualsOne", .raw = prefix ++ "=" ++ suffix, .expected = prefix ++ "=" ++ suffix },
        .{ .name = "PureEqualsTwo", .raw = prefix ++ "==" ++ suffix, .expected = prefix ++ "==" ++ suffix },
        .{ .name = "PureEqualsThree", .raw = prefix ++ "===" ++ suffix, .expected = prefix ++ "<h1>=</h1>" ++ suffix },
        .{ .name = "PureEqualsFour", .raw = prefix ++ "====" ++ suffix, .expected = prefix ++ "<h1>==</h1>" ++ suffix },
        .{ .name = "PureEqualsFive", .raw = prefix ++ "=====" ++ suffix, .expected = prefix ++ "<h2>=</h2>" ++ suffix },
        .{ .name = "PureEqualsSix", .raw = prefix ++ "======" ++ suffix, .expected = prefix ++ "<h2>==</h2>" ++ suffix },
        .{ .name = "PureEqualsTwelve", .raw = prefix ++ "============" ++ suffix, .expected = prefix ++ "<h5>==</h5>" ++ suffix },
        .{ .name = "PureEqualsThirteen", .raw = prefix ++ "=============" ++ suffix, .expected = prefix ++ "<h6>=</h6>" ++ suffix },
        .{ .name = "PureEqualsFourteen", .raw = prefix ++ "==============" ++ suffix, .expected = prefix ++ "<h6>==</h6>" ++ suffix },
        .{ .name = "PureEqualsSeventeen", .raw = prefix ++ "=================" ++ suffix, .expected = prefix ++ "<h6>=====</h6>" ++ suffix },
        .{ .name = "PureEqualsSixtyFour", .raw = prefix ++ "================================================================" ++ suffix, .expected = prefix ++ "<h6>====================================================</h6>" ++ suffix },
        .{ .name = "ControlJoinedEquals", .raw = prefix ++ "===__NOEDITSECTION__===" ++ suffix, .expected = prefix ++ "<h2>==</h2>" ++ suffix },
        .{ .name = "IndentedPureEquals", .raw = prefix ++ " ======" ++ suffix, .expected = prefix ++ " ======" ++ suffix },
        .{ .name = "PrePureEquals", .raw = prefix ++ "<pre>======</pre>" ++ suffix, .expected = prefix ++ "<pre>======</pre>" ++ suffix },
        .{ .name = "EntityHeadingTitle", .raw = prefix ++ "==&#61;&#61;==" ++ suffix, .expected = prefix ++ "<h2>==</h2>" ++ suffix },
        .{ .name = "ProtectedPureEquals", .raw = prefix ++ "<nowiki>======</nowiki>" ++ suffix, .expected = prefix ++ "<nowiki>======</nowiki>" ++ suffix },
        .{ .name = "EntityPureEquals", .raw = prefix ++ "&#61;&#61;&#61;&#61;&#61;&#61;" ++ suffix, .expected = prefix ++ "&#61;&#61;&#61;&#61;&#61;&#61;" ++ suffix },
    };
    const output = try std.fs.path.join(h.a, &.{ parent, "empty-heading-provenance" });
    var writer = try encoder.blob_builder.Writer.init(h.io, h.a, output); defer writer.deinit();
    const codes: encoder.blob_builder.LanguageCodes = .{ .get_fn = poemFixtureLanguage };
    writer.language_codes = codes;
    for (cases) |case| {
        const expanded = (try worker.expand(h.a, 0, try fixturePageIdentity(worker.io, h.a, worker.root, 0, "plain"), "plain", case.raw)) orelse return error.UnexpectedSkip;
        try h.require(!expanded.unsupported_parser_function, "empty heading uses the normal supported native path");
        try writer.addExpandedPageWithReasonsAndPhases(h.a, .{ .id = 0, .kind = .language }, case.name, expanded.source, case.raw, null, &.{}, expanded.poem_metadata, expanded.missing_dependency_metadata);
    }
    const stats = try writer.finish(codes);
    try h.require(stats.language_records == cases.len and stats.language_blobs == 1, "all empty heading controls publish exactly once under explicit English");
    for (cases) |case| {
        const actual = try readPoemRecord(h, output, "English", case.name);
        const expected_payload = try encoder.presentation_document.compileReportedWithLinkTrailAlloc(h.a, case.name, .language, "English", "en", case.expected, null, .{}, null, null);
        const expected = try encoder.presentation_codec.decodeAlloc(h.a, expected_payload, case.name, .language, .{ .code = "en", .heading = "English" });
        try std.testing.expectEqualDeep(expected.entry.sections, actual.stored.entry.sections);
        try h.require(std.mem.eql(u8, actual.payload, try encoder.presentation_codec.encodeAlloc(h.a, actual.stored)), "empty heading payload roundtrips without source or marker fallback");
        try h.require(std.mem.indexOf(u8, actual.payload, "<span></span>") == null and std.mem.indexOf(u8, actual.payload, "<noinclude/>") == null, "no build-only empty inline body survives semantic payload");
        if (case.empty_h3) {
            var found: usize = 0;
            for (actual.stored.entry.sections) |section| if (section.level == 3 and section.title.len == 0) { found += 1; };
            try h.require(found == 1, "comment and whitespace-only titles retain one empty H3 semantic boundary");
        }
    }
}

const invocation_shared_reader_source =
    \\return {
    \\ read=function() return integration_shared_value end,
    \\ call=function() return integration_shared_function() end
    \\}
;

const invocation_shared_root_probe_source =
    \\integration_shared_value = 7
    \\integration_shared_function = function() return 'first' end
    \\local shared_reader = require('Module:IntegrationSharedReader')
    \\local returned_read = shared_reader.read
    \\assert(shared_reader.read() == 7 and shared_reader.call() == 'first', 'caller globals visible in required module')
    \\integration_shared_value = false
    \\integration_shared_function = function() return 'second' end
    \\assert(returned_read() == false and shared_reader.call() == 'second', 'late global and global-function rebinding')
    \\assert(require('Module:IntegrationSharedReader') == shared_reader, 'shared reader require identity')
    \\local original_environment = _G
    \\_G = nil
    \\integration_shared_value = 11
    \\assert(original_environment.integration_shared_value == 11 and returned_read() == 11, 'G variable is not the actual environment pointer')
    \\_G = {}
    \\rawset(original_environment, 'integration_shared_value', 13)
    \\assert(returned_read() == 13 and rawget(original_environment, 'integration_shared_value') == 13, 'saved environment alias remains authoritative')
    \\_G = original_environment
    \\for retry=1,2 do
    \\ local ok, err = pcall(require, 'Module:IntegrationSharedBroken')
    \\ assert(not ok and tostring(err):find('shared initializer failure', 1, true), 'initializer error remains visible and retry is not a load loop')
    \\ assert(returned_read() == 'written before failure', 'caught initializer error preserves ordinary global writes')
    \\end
    \\integration_shared_loads = 0
    \\local nil_name = 'Module:IntegrationSharedNil'
    \\assert(require(nil_name) == true and integration_shared_loads == 1, 'nil return caches true')
    \\assert(require(nil_name) == true and integration_shared_loads == 1, 'truthy require cache avoids another root')
    \\package.loaded[nil_name] = false
    \\assert(require(nil_name) == true and integration_shared_loads == 2, 'explicit false cache reloads')
    \\package.loaded[nil_name] = nil
    \\assert(require(nil_name) == true and integration_shared_loads == 3, 'explicit nil cache reloads')
    \\integration_shared_value = nil
    \\integration_shared_function = nil
;

const invocation_native_probe_source =
    \\return {run=function(frame)
    \\ local n = tonumber(frame.args[1])
    \\ assert(n == 17 or n == 19 or n == 31 or n == 37)
    \\ assert(export == nil and integration_declension_value == nil, 'separate invocations and pages start without the prior export environment')
    \\ integration_declension_value = n
    \\ local declension = require('Module:IntegrationDeclensionParent')
    \\ local sibling = require('Module:IntegrationDeclensionSibling')
    \\ assert(declension == export and sibling.read() == declension, 'parent child nested and sibling modules share the reassigned export table')
    \\ assert(declension['νίκη']() == n and declension['γνώμη']() == n, 'returned child exports use the active invocation globals')
    \\ integration_declension_value = false
    \\ assert(declension['νίκη']() == false and declension['γνώμη']() == false, 'late caller writes remain visible through both defining modules')
    \\ assert(require('Module:IntegrationDeclensionParent') == declension and require('Module:IntegrationDeclensionChild') == declension, 'same invocation require identities survive late writes')
    \\ integration_declension_value = nil
    \\ assert(declension['νίκη']() == nil and declension['γνώμη']() == nil, 'nil does not restore an older module environment')
    \\ local dependency = require('Module:IntegrationExportDependency')
    \\ local nested = dependency.child
    \\ assert(nested.x == 7, 'fresh invocation restores the dependency prototype')
    \\ local warm
    \\ if n == 17 then
    \\  warm = require('Module:IntegrationExportWarm')
    \\  assert(warm.value == 7, 'unchanged initializer establishes the warm template')
    \\ end
    \\ nested.x = n
    \\ local cold = require('Module:IntegrationExportCold')
    \\ assert(cold.value == n, 'first initializer after a nested dependency write is not promoted with a stale value')
    \\ if n ~= 17 then
    \\  warm = require('Module:IntegrationExportWarm')
    \\  assert(warm.value == n, 'warm initializer follows a helper-defined static require and current nested value')
    \\ else
    \\  assert(require('Module:IntegrationExportWarm') == warm and warm.value == 7, 'same-invocation require keeps the previously captured value')
    \\ end
    \\ nested.x = false
    \\ assert(require('Module:IntegrationExportCold') == cold and cold.value == n, 'late false does not rerun the same invocation initializer')
    \\ nested.x = nil
    \\ assert(require('Module:IntegrationExportDependency') == dependency and dependency.child == nested and nested.x == nil, 'nested deletion preserves module and shared descendant identity')
    \\ integration_required_value = n
    \\ local captured_global = require('Module:IntegrationInvocationConsumer')
    \\ assert(captured_global.value == n, 'transitive initializer global dependency is not frozen across invocations')
    \\ integration_required_value = false
    \\ assert(require('Module:IntegrationInvocationConsumer') == captured_global and captured_global.value == n, 'same-invocation require cache retains its captured scalar')
    \\ integration_required_value = nil
    \\ local original = math.abs
    \\ local original_mt = getmetatable(math)
    \\ if n == 17 then
    \\  local warm_field = require('Module:IntegrationPristineFieldCapture')
    \\  local warm_metatable = require('Module:IntegrationPristineMetatableCapture')
    \\  assert(warm_field.value == original and warm_metatable.value == original_mt, 'pristine initializers establish reusable library-dependent templates')
    \\ end
    \\ math.abs = n
    \\ local captured = require('Module:IntegrationNativeFieldCapture')
    \\ assert(captured.value == n, 'changed builtin table field is not frozen from another invocation')
    \\ if n ~= 17 then
    \\  local changed = require('Module:IntegrationPristineFieldCapture')
    \\  assert(changed.value == n, 'pristine-first field template is guarded against later invocation mutation')
    \\ end
    \\ math.abs = original
    \\ assert(require('Module:IntegrationNativeFieldCapture') == captured and captured.value == n, 'ordinary same-invocation require cache retains captured value')
    \\ setmetatable(math, {marker=n})
    \\ local metadata = require('Module:IntegrationNativeMetatableCapture')
    \\ assert(metadata.value.marker == n, 'changed builtin owner metatable is not frozen from another invocation')
    \\ if n ~= 17 then
    \\  local changed = require('Module:IntegrationPristineMetatableCapture')
    \\  assert(changed.value.marker == n, 'pristine-first owner-metatable template is guarded against later invocation mutation')
    \\ end
    \\ setmetatable(math, original_mt)
    \\ local private = mw.loadData('Module:IntegrationPrivateEnvironmentData')
    \\ assert(private.value == 'private child' and integration_private_value == nil, 'nested loadData environment does not publish its globals')
    \\ assert(not pcall(function() private.value = 'changed' end), 'nested loadData data remains readonly')
    \\ return 'shared native environment:' .. n
    \\end}
;
