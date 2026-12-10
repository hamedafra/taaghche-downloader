#!/usr/bin/env luajit
---------------------------------------------------------------------------
-- test_crypto — prove the pure-Lua crypto against pycryptodome, then decrypt
-- real Taaghche books with it.
--
--   luajit test_crypto.lua vectors.txt                 # vectors only
--   luajit test_crypto.lua vectors.txt --books         # + real containers
--   luajit test_crypto.lua vectors.txt --book <id> <container> <indexdata> <out>
--
-- Nothing here is trusted: every primitive is compared to a vector generated
-- by make_vectors.py, and the book stage is compared by md5 in run.sh.
---------------------------------------------------------------------------

package.path = table.concat({
    "../../koreader/taaghche.koplugin/?.lua",
    package.path,
}, ";")

local backend = require("_core.crypto.backend")
local aes = backend.aes
local chacha = backend.chacha
local b64 = backend.b64
local tq = require("_core.crypto.taaghche")
local bitops = require("_core.crypto.bitops")

local pass, fail = 0, 0
local failures = {}
local by_name = {}

local function show(v)
    if type(v) ~= "string" then return tostring(v) end
    local t = {}
    for i = 1, math.min(#v, 12) do t[i] = ("%02x"):format(v:byte(i)) end
    return #t .. "[" .. table.concat(t) .. "]"
end

local function hex2bin(s)
    return (s:gsub("%x%x", function(p) return string.char(tonumber(p, 16)) end))
end

local function check(name, got, want)
    by_name[name] = by_name[name] or { pass = 0, fail = 0 }
    if got == want then
        pass = pass + 1
        by_name[name].pass = by_name[name].pass + 1
    else
        fail = fail + 1
        by_name[name].fail = by_name[name].fail + 1
        failures[#failures + 1] = string.format("%-14s got %-22s want %-22s (len %d vs %s)",
            name, show(got), show(want), type(got) == "string" and #got or -1,
            type(want) == "string" and #want or "?")
    end
end

local function readfile(p)
    local f = assert(io.open(p, "rb"))
    local s = f:read("a")
    f:close()
    return s
end

local function writefile(p, s)
    local f = assert(io.open(p, "wb"))
    f:write(s)
    f:close()
end

--------------------------------------------------------------------- vectors

--- Split on a literal separator, keeping empty fields.
local function split(line, sep)
    local out, from = {}, 1
    while true do
        local a, b = line:find(sep, from, true)
        if not a then
            out[#out + 1] = line:sub(from)
            return out
        end
        out[#out + 1] = line:sub(from, a - 1)
        from = b + 1
    end
end

local function run_vectors(path)
    for line in io.lines(path) do
        if #line > 0 then
            local f = split(line, "|")
            local name = f[1]
            -- every field after the name is hex, so `h(i)` is field i+1
            local function h(i) return hex2bin(f[i + 1] or "") end

            if name == "aes_ecb_enc" then
                check(name, aes.ecb_encrypt(h(1), h(2)), h(3))
            elseif name == "aes_ecb_dec" then
                check(name, aes.ecb_decrypt(h(1), h(2)), h(3))
            elseif name == "aes_cbc_enc" then
                check(name, aes.cbc_encrypt(h(1), h(2), h(3)), h(4))
            elseif name == "aes_cbc_dec" then
                check(name, aes.cbc_decrypt(h(1), h(2), h(3)), h(4))
            elseif name == "chacha_ks" then
                check(name, chacha.keystream(h(1), h(2), tonumber(f[4])), h(4))
            elseif name == "chacha_xor" then
                check(name, chacha.xor(h(1), h(2), h(3)), h(4))
            elseif name == "pkcs7" then
                check(name, aes.pkcs7_unpad(h(1)), h(2))
            elseif name == "b64" then
                check(name, b64.decode(h(1)), h(2))
            elseif name == "b64enc" then
                check(name, b64.encode(h(1)), h(2))
            else
                print("  ?? unknown vector " .. tostring(name))
            end
        end
    end
end

--------------------------------------------------------------------- books

--- Decrypt one container with the Lua path and write the plaintext.
local function do_book(book_id, container_path, blob, out_path, ctype)
    local data = readfile(container_path)
    local build = tq.BUILDS[tq.DEFAULT_BUILD]

    local record, err = tq.record_from_blob(blob, build)
    if not record then
        print(string.format("book %s: record_from_blob failed: %s", book_id, tostring(err)))
        return false
    end
    local keystr = tq.keystr_from_record(record, build)
    print(string.format("book %-8s container %7d B  record %d B  keystr %s",
          tostring(book_id), #data, #record, tq.hex(keystr)))

    local t0 = os.clock()
    local plain, perr = tq.decode_container(data, keystr, build, ctype or "auto")
    local dt = os.clock() - t0
    if not plain then
        print("  decode failed: " .. tostring(perr))
        return false
    end
    writefile(out_path, plain)
    print(string.format("           plaintext %7d B  magic %q  -> %s",
          #plain, plain:sub(1, 5), out_path))
    print(string.format("           %.2f s  (%.2f MB/s on this box)",
          dt, (#data / 1048576) / (dt > 0 and dt or 1e-9)))
    return true
end

--------------------------------------------------------------------- main

local vectors = assert(arg[1], "usage: luajit test_crypto.lua vectors.txt [--books]")
print("bit-ops source : " .. tostring(bitops.source))
print("crypto backend : " .. backend.name)

run_vectors(vectors)
print(string.format("vectors        : %d pass, %d fail", pass, fail))
local names = {}
for n in pairs(by_name) do names[#names + 1] = n end
table.sort(names)
for _, n in ipairs(names) do
    local c = by_name[n]
    print(string.format("  %-14s %2d/%2d%s", n, c.pass, c.pass + c.fail,
                        c.fail == 0 and "" or "   <-- FAIL"))
end
for _, f in ipairs(failures) do print("  " .. f) end

if arg[2] == "--books" then
    -- The three books the RE pass verified.  Containers are the ones pulled off
    -- the phone; blobs come from fetch_blobs.py.  run.sh md5-compares the
    -- outputs against the Python decoder's.
    local A = "../../harnesses/android/"
    local jobs = {
        { "21447",  A .. "backup_21447/21447_3.epub", "/tmp/tqblob_21447.txt",  "/tmp/tqlua_21447.epub", "epub" },
        { "14771",  A .. "phonebooks/14771_3.epub",   "/tmp/tqblob_14771.txt",  "/tmp/tqlua_14771.epub", "epub" },
        { "349422", A .. "phonebooks3/349422_1.pdf",  "/tmp/tqblob_349422.txt", "/tmp/tqlua_349422.pdf", "pdf" },
    }
    for _, j in ipairs(jobs) do
        local okf = io.open(j[2], "rb")
        local okb = io.open(j[3], "r")
        if okf and okb then
            local blob = okb:read("a")
            okb:close()
            do_book(j[1], j[2], blob, j[4], j[5])
        else
            print(string.format("book %-8s skipped (no %s / %s)", j[1], j[2], j[3]))
        end
    end
end

print(string.format("\n%s  %d pass, %d fail", fail == 0 and "ALL PASS" or "FAILURES", pass, fail))
os.exit(fail == 0 and 0 or 1)