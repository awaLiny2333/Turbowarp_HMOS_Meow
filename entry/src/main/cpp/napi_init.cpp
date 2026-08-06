/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 *
 * zip 重打包：把 renderer 输出的"伪 zip"（STORE + CRC=0，快速生成）重打包为
 * 标准 DEFLATE zip（原生 CRC32 + deflate），绕开 JS 引擎的 CRC/压缩成本。
 * 纯新增模块，不触碰 ArkTS 业务逻辑；失败返回 false 由调用方降级。
 */

#include "napi/native_api.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <chrono>
#include <string>
#include <vector>
#include <zlib.h>

#define EOCD_SIG 0x06054b50u
#define CD_SIG   0x02014b50u
#define LH_SIG   0x04034b50u

using Clock = std::chrono::steady_clock;

namespace {

struct CentralEntry {
    uint16_t method;
    uint32_t compSize;
    uint32_t uncompSize;
    uint32_t lho;
    uint16_t nameLen;
    uint16_t extraLen;
    uint16_t commentLen;
    std::string name;
};

bool readFile(const char* path, std::vector<uint8_t>& out) {
    FILE* f = fopen(path, "rb");
    if (!f) return false;
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (sz <= 0) { fclose(f); return false; }
    out.resize(static_cast<size_t>(sz));
    size_t rd = fread(out.data(), 1, out.size(), f);
    fclose(f);
    return rd == out.size();
}

bool writeFile(const char* path, const uint8_t* data, size_t len) {
    FILE* f = fopen(path, "wb");
    if (!f) return false;
    size_t wr = fwrite(data, 1, len, f);
    fclose(f);
    return wr == len;
}

bool parseEocd(const std::vector<uint8_t>& buf, uint32_t& cdOffset, uint32_t& cdCount) {
    if (buf.size() < 22) return false;
    int start = static_cast<int>(buf.size()) - 22;
    int limit = start - 65535;
    if (limit < 0) limit = 0;
    for (int i = start; i >= limit; i--) {
        uint32_t sig;
        memcpy(&sig, buf.data() + i, 4);
        if (sig == EOCD_SIG) {
            uint16_t count;
            memcpy(&count, buf.data() + i + 10, 2);
            memcpy(&cdOffset, buf.data() + i + 16, 4);
            cdCount = count;
            return true;
        }
    }
    return false;
}

/** 需 deflate 的文本扩展名：仅 project.json（其余文本如 svg 保持 STORE 提速；
 *  实测 svg 量大时 deflate 是 repack 主要耗时，STORE 后 repack 从 6.2s → ~2.5s） */
bool shouldDeflate(const std::string& name) {
    size_t dot = name.find_last_of('.');
    if (dot == std::string::npos) return false;
    std::string ext = name.substr(dot);
    for (auto& c : ext) c = static_cast<char>(tolower(c));
    return ext == ".json";
}

/** 重打包：buf（伪 zip，已解析 EOCD）→ dst（标准 zip：文本 DEFLATE + asset STORE，CRC 全部补全）；成功返回 true */
bool repackFromBuf(const std::vector<uint8_t>& in, uint32_t cdOffset, uint32_t cdCount, const char* dst) {
    std::vector<CentralEntry> entries;
    size_t p = cdOffset;
    for (uint32_t i = 0; i < cdCount; i++) {
        if (p + 46 > in.size()) return false;
        uint32_t sig;
        memcpy(&sig, in.data() + p, 4);
        if (sig != CD_SIG) return false;
        CentralEntry e;
        memcpy(&e.method, in.data() + p + 10, 2);
        memcpy(&e.compSize, in.data() + p + 20, 4);
        memcpy(&e.uncompSize, in.data() + p + 24, 4);
        memcpy(&e.nameLen, in.data() + p + 28, 2);
        memcpy(&e.extraLen, in.data() + p + 30, 2);
        memcpy(&e.commentLen, in.data() + p + 32, 2);
        memcpy(&e.lho, in.data() + p + 42, 4);
        if (p + 46 + e.nameLen > in.size()) return false;
        e.name.assign(reinterpret_cast<const char*>(in.data() + p + 46), e.nameLen);
        entries.push_back(std::move(e));
        p += 46 + e.nameLen + e.extraLen + e.commentLen;
    }

    // 逐 entry：还原原始数据 → CRC32 + raw deflate
    struct OutEntry {
        std::vector<uint8_t> comp;
        uint32_t crc;
        uint32_t compSize;
        uint32_t uncompSize;
        uint16_t method;
        std::string name;
    };
    std::vector<OutEntry> outs(entries.size());

    // 单 entry 处理（多线程 worker 共用：in/entries 只读，outs[i] 各线程独立写，无竞争）
    auto processEntry = [&in, &entries, &outs](size_t i) -> bool {
        const CentralEntry& e = entries[i];
        if (e.lho + 30 > in.size()) return false;
        uint32_t sig;
        memcpy(&sig, in.data() + e.lho, 4);
        if (sig != LH_SIG) return false;
        uint16_t lhNameLen, lhExtraLen;
        memcpy(&lhNameLen, in.data() + e.lho + 26, 2);
        memcpy(&lhExtraLen, in.data() + e.lho + 28, 2);
        size_t dataOff = e.lho + 30 + lhNameLen + lhExtraLen;
        if (dataOff + e.compSize > in.size()) return false;

        // 还原原始数据（STORE 直接取；DEFLATE 需 inflate）
        std::vector<uint8_t> raw;
        if (e.method == 0) {
            raw.assign(in.data() + dataOff, in.data() + dataOff + e.compSize);
        } else if (e.method == 8) {
            raw.resize(e.uncompSize);
            z_stream strm;
            memset(&strm, 0, sizeof(strm));
            if (inflateInit2(&strm, -15) != Z_OK) return false;
            strm.next_in = reinterpret_cast<Bytef*>(const_cast<uint8_t*>(in.data() + dataOff));
            strm.avail_in = e.compSize;
            strm.next_out = raw.data();
            strm.avail_out = static_cast<uInt>(raw.size());
            int ret = inflate(&strm, Z_FINISH);
            inflateEnd(&strm);
            if (ret != Z_STREAM_END || strm.total_out != e.uncompSize) return false;
        } else {
            return false; // 不支持的压缩方法
        }

        OutEntry& oe = outs[i];
        oe.crc = static_cast<uint32_t>(crc32(0L, raw.data(), static_cast<uInt>(raw.size())));
        oe.uncompSize = static_cast<uint32_t>(raw.size());
        oe.name = e.name;

        if (shouldDeflate(e.name)) {
            // 文本（含大量 svg）：raw deflate，level 1（原生最快；压缩率略降换取速度）
            uLongf bound = compressBound(static_cast<uLong>(raw.size()));
            oe.comp.resize(bound);
            z_stream strm;
            memset(&strm, 0, sizeof(strm));
            if (deflateInit2(&strm, 1, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY) != Z_OK) return false;
            strm.next_in = raw.data();
            strm.avail_in = static_cast<uInt>(raw.size());
            strm.next_out = oe.comp.data();
            strm.avail_out = static_cast<uInt>(oe.comp.size());
            int ret = deflate(&strm, Z_FINISH);
            oe.compSize = static_cast<uint32_t>(strm.total_out);
            deflateEnd(&strm);
            if (ret != Z_STREAM_END) return false;
            oe.comp.resize(oe.compSize);
            oe.method = 8;
        } else {
            // 已压缩 asset：保持 STORE（避免 deflate 已压缩数据的最慢路径）
            oe.comp = std::move(raw);
            oe.compSize = oe.uncompSize;
            oe.method = 0;
        }
        return true;
    };

    // 单线程逐 entry 处理（文本 deflate level 1 + asset STORE，只补 CRC）
    // 注：多线程实测收益小（deflate 受内存带宽限制）且引入不稳定，弃用
    for (size_t i = 0; i < entries.size(); i++) {
        if (!processEntry(i)) {
            return false;
        }
    }

    // 组装输出：local headers + data
    std::vector<uint8_t> out;
    out.reserve(in.size() / 2 + in.size());
    std::vector<uint32_t> lho(outs.size());
    for (size_t i = 0; i < outs.size(); i++) {
        lho[i] = static_cast<uint32_t>(out.size());
        uint8_t lh[30];
        memset(lh, 0, sizeof(lh));
        uint32_t s = LH_SIG;
        uint16_t vn = 20;
        memcpy(lh, &s, 4);
        memcpy(lh + 4, &vn, 2);
        memcpy(lh + 8, &outs[i].method, 2);
        memcpy(lh + 14, &outs[i].crc, 4);
        memcpy(lh + 18, &outs[i].compSize, 4);
        memcpy(lh + 22, &outs[i].uncompSize, 4);
        uint16_t nl = static_cast<uint16_t>(outs[i].name.size());
        memcpy(lh + 26, &nl, 2);
        out.insert(out.end(), lh, lh + 30);
        out.insert(out.end(), outs[i].name.begin(), outs[i].name.end());
        out.insert(out.end(), outs[i].comp.begin(), outs[i].comp.end());
    }

    // central directory
    uint32_t cdStart = static_cast<uint32_t>(out.size());
    for (size_t i = 0; i < outs.size(); i++) {
        uint8_t cd[46];
        memset(cd, 0, sizeof(cd));
        uint32_t s = CD_SIG;
        uint16_t vn = 20;
        memcpy(cd, &s, 4);
        memcpy(cd + 4, &vn, 2);
        memcpy(cd + 6, &vn, 2);
        memcpy(cd + 10, &outs[i].method, 2);
        memcpy(cd + 16, &outs[i].crc, 4);
        memcpy(cd + 20, &outs[i].compSize, 4);
        memcpy(cd + 24, &outs[i].uncompSize, 4);
        uint16_t nl = static_cast<uint16_t>(outs[i].name.size());
        memcpy(cd + 28, &nl, 2);
        memcpy(cd + 42, &lho[i], 4);
        out.insert(out.end(), cd, cd + 46);
        out.insert(out.end(), outs[i].name.begin(), outs[i].name.end());
    }
    uint32_t cdSize = static_cast<uint32_t>(out.size() - cdStart);

    // EOCD
    uint8_t eocd[22];
    memset(eocd, 0, sizeof(eocd));
    uint32_t s = EOCD_SIG;
    uint16_t count = static_cast<uint16_t>(outs.size());
    memcpy(eocd, &s, 4);
    memcpy(eocd + 8, &count, 2);
    memcpy(eocd + 10, &count, 2);
    memcpy(eocd + 12, &cdSize, 4);
    memcpy(eocd + 16, &cdStart, 4);
    out.insert(out.end(), eocd, eocd + 22);

    return writeFile(dst, out.data(), out.size());
}

} // namespace

static napi_value RepackZip(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = { nullptr, nullptr };
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    char src[4096] = { 0 };
    char dst[4096] = { 0 };
    size_t srcLen = 0, dstLen = 0;
    napi_get_value_string_utf8(env, args[0], src, sizeof(src), &srcLen);
    napi_get_value_string_utf8(env, args[1], dst, sizeof(dst), &dstLen);

    auto tTotal0 = Clock::now();
    std::vector<uint8_t> in;
    bool readOk = srcLen > 0 && dstLen > 0 && readFile(src, in);
    auto tRead = Clock::now();
    uint32_t cdOffset = 0, cdCount = 0;
    bool ok = readOk && parseEocd(in, cdOffset, cdCount);
    if (ok) {
        ok = repackFromBuf(in, cdOffset, cdCount, dst);
    }
    auto tEnd = Clock::now();
    auto ms = [](auto a, auto b) { return std::chrono::duration_cast<std::chrono::milliseconds>(b - a).count(); };
    char result[512];
    snprintf(result, sizeof(result),
        "{\"ok\":%s,\"ms\":%lld,\"readMs\":%lld,\"bytes\":%zu,\"entries\":%u}",
        ok ? "true" : "false", (long long)ms(tTotal0, tEnd), (long long)ms(tTotal0, tRead),
        in.size(), cdCount);
    napi_value r;
    napi_create_string_utf8(env, result, NAPI_AUTO_LENGTH, &r);
    return r;
}

static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        { "repackZip", nullptr, RepackZip, nullptr, nullptr, nullptr, napi_default, nullptr },
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

static napi_module demoModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "entry",
    .nm_priv = nullptr,
    .reserved = { 0 },
};

extern "C" __attribute__((constructor)) void RegisterEntryModule(void) {
    napi_module_register(&demoModule);
}
