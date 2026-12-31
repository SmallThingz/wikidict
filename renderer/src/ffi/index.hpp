#pragma once
#include <algorithm>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <string_view>
#include <zlib.h>

namespace wikiblob {

// WIKBLB09 maps the title index directly from disk. Each lookup expands one
// independent zlib block. Check offsets on access for externally opened files.
class Index {
    using View = std::string_view;
    static constexpr size_t maxBlock = 64u << 20;
    View file, rows, blocks, names;
    static void check(bool ok) {
        if (!ok) throw std::invalid_argument("Invalid WikiBlob index or compressed block");
    }
    static uint32_t word(View bytes, size_t offset) {
        check(offset <= bytes.size() && bytes.size() - offset >= 4);
        auto p = reinterpret_cast<const unsigned char *>(bytes.data()+offset);
        return uint32_t(p[0]) | uint32_t(p[1]) << 8 | uint32_t(p[2]) << 16 | uint32_t(p[3]) << 24;
    }
    uint32_t start(size_t block) const { return word(blocks, block*4); }
    uint32_t name(size_t i) const { return word(rows,i*12); }
    uint32_t id(size_t i) const { return word(rows,i*12+4); }
    uint32_t offset(size_t i) const { return word(rows,i*12+8); }
public:
    Index(View data, size_t headerEnd) : file(data) {
        const size_t count = word(file,headerEnd), nblocks = word(file,headerEnd+4);
        check(count && nblocks && nblocks <= count && file.size() <= UINT32_MAX);
        const uint64_t rowPos = headerEnd + 8;
        const uint64_t blockPos = rowPos + count*12ull;
        const uint64_t namePos = blockPos + (nblocks+1)*4ull;
        check(namePos < file.size());
        rows = file.substr(rowPos,blockPos-rowPos);
        blocks = file.substr(blockPos,namePos-blockPos);
        check(namePos < start(0) && start(0) < file.size() && start(nblocks) == file.size());
        names = file.substr(namePos,start(0)-namePos);
        check(!name(0) && !id(0) && !offset(0) && id(count-1) == nblocks-1);
    }
    size_t size() const { return rows.size()/12; }
    size_t bytes() const { return rows.size()+blocks.size()+names.size()+8; }
    View title(size_t i) const {
        const size_t a = name(i), b = i+1 == size() ? names.size() : name(i+1);
        check(a+1 < b && b <= names.size() && b-a <= (1u<<20)+1 && !names[b-1]);
        return names.substr(a,b-a-1);
    }
    void unpack(size_t i, std::string &scratch) const {
        const size_t block = id(i);
        const size_t a = start(block), b = start(block+1);
        check(a >= start(0) && a < b && b <= file.size());
        z_stream z{};
        check(inflateInit(&z) == Z_OK);
        struct End { z_stream *z; ~End() { inflateEnd(z); } } end{&z};
        z.next_in = reinterpret_cast<Bytef *>(const_cast<char *>(file.data()+a));
        z.avail_in = b-a;
        scratch.resize(65536);
        for (;;) {
            z.next_out = reinterpret_cast<Bytef *>(scratch.data()+z.total_out);
            z.avail_out = scratch.size() - z.total_out;
            const int status = inflate(&z, Z_NO_FLUSH);
            if (status == Z_STREAM_END) break;
            check(status == Z_OK && !z.avail_out && scratch.size() < maxBlock);
            scratch.resize(scratch.size()*2);
        }
        check(!z.avail_in);
        scratch.resize(z.total_out);
    }
    // Interactive lookup needs one record, not the entire expanded block.
    // Bulk import/validation still uses unpack() once per block.
    std::string readRecord(size_t i) const {
        check(i < size());
        const size_t block = id(i);
        check(block < blocks.size()/4-1);
        const size_t a = start(block), b = start(block+1);
        check(a >= start(0) && a < b && b <= file.size());
        const size_t first = offset(i);
        const bool known = i+1 < size() && id(i+1) == block;
        const size_t last = known ? offset(i+1) : maxBlock;
        check(first < last && last <= maxBlock);

        z_stream z{};
        check(inflateInit(&z) == Z_OK);
        struct End { z_stream *z; ~End() { inflateEnd(z); } } end{&z};
        z.next_in = reinterpret_cast<Bytef *>(const_cast<char *>(file.data()+a));
        z.avail_in = b-a;
        constexpr size_t chunk = 65536;
        char discard[chunk];
        std::string result;
        for (;;) {
            const size_t used = z.total_out;
            if (used >= first && used < last) {
                const size_t written = used-first;
                if (result.empty())
                    result.resize(std::min(last-first, known ? std::max(chunk,b-a) : size_t(4096)));
                else if (written == result.size())
                    result.resize(std::min(last-first,result.size()*2));
                z.next_out = reinterpret_cast<Bytef *>(result.data()+written);
                z.avail_out = std::min(chunk,result.size()-written);
            } else {
                z.next_out = reinterpret_cast<Bytef *>(discard);
                z.avail_out = used < first ? std::min(chunk,first-used) : chunk;
            }
            const auto input = z.avail_in;
            const int status = inflate(&z,Z_NO_FLUSH);
            check(z.total_out <= maxBlock);
            if (status == Z_STREAM_END) break;
            check(status == Z_OK && (z.total_out > used || z.avail_in < input));
        }
        check(!z.avail_in);
        const size_t endOffset = known ? last : z.total_out;
        check(first < endOffset && endOffset <= z.total_out);
        result.resize(endOffset-first);
        check(View(result).starts_with("KAI1"));
        return result;
    }
    bool first(size_t i) const { return !i || id(i-1) != id(i); }
    View record(size_t i, View block) const {
        const size_t a = offset(i), b = i+1 == size() || first(i+1) ? block.size() : offset(i+1);
        check(b <= block.size() && a < b && block.substr(a,b-a).starts_with("KAI1"));
        return block.substr(a,b-a);
    }
    void verifyRow(size_t i) const {
        auto key = title(i);
        check(key.find('\0') == View::npos && (!i || title(i-1) < key));
        if (first(i)) {
            const size_t block = id(i);
            check(!offset(i) && (!i || block == id(i-1)+1) && start(block) < start(block+1));
        } else check(offset(i) > offset(i-1) && offset(i) < maxBlock);
    }
};

}
