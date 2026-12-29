#include "dict.h"
#include <nlohmann/json.hpp>
#include <algorithm>
#include <bit>
#include <filesystem>
#include <fcntl.h>
#include <memory>
#include <random>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

using Json = nlohmann::json;
using View = std::string_view;
namespace fs = std::filesystem;
constexpr size_t MiB = 1 << 20;

static void require(bool ok) {
    if (!ok) throw std::invalid_argument("Invalid argument or unsupported Kaikki record");
}

struct Cursor {
    View bytes;
    View take(size_t n) {
        require(n <= bytes.size());
        auto v = bytes.substr(0,n);
        bytes.remove_prefix(n);
        return v;
    }
    unsigned byte() { return (unsigned char)take(1)[0]; }
    uint32_t word() {
        uint32_t n = 0;
        for (int shift=0; shift<32; shift+=8) n |= byte()<<shift;
        return n;
    }
    View field() { return take(word()); }
    View terminated() {
        auto n=bytes.find('\0');
        require(n<=32*MiB);
        auto v=take(n);
        take(1);
        return v;
    }
    View name() {
        size_t n = bytes.find('\0');
        require(n && n<=MiB);
        auto v = take(n);
        take(1);
        return v;
    }
    View record() {
        unsigned n=0;
        for (int shift=0; shift<28; shift+=7) {
            unsigned b=byte();
            n |= (b&127)<<shift;
            if (b<128) {
                require(n>=7 && n<=64*MiB && (shift==0 || b));
                return take(n);
            }
        }
        throw std::invalid_argument("Bad record length");
    }
    void zeros(size_t n) { require(take(n).find_first_not_of('\0')==View::npos); }
};

struct Header { View code, language; };
static Header header(Cursor &c) {
    require(c.take(9)=="WIKBLB08\1");
    return {c.name(),c.name()};
}

// Published DPR2 records carry explicit layout. KAI1 infers it from each tag.
static Json entry(Header h, View title, Cursor c) {
    auto magic=c.take(4);
    bool compact=magic=="KAI1";
    require(compact || magic=="DPR2");
    if (!compact) c.zeros(4);
    unsigned count=compact ? 0 : c.word();
    Json sections=Json::array(), indices=Json::array();
    unsigned budget=1000000;
    for (unsigned i=0; compact ? !c.bytes.empty() : i<count; ++i) {
        require(budget--);
        if (!compact) require(c.byte()==3);
        auto heading=compact ? c.terminated() : c.field();
        require(!heading.empty());
        Json blocks=Json::array();
        Json extras[5]; // KAI1 tags 4..8, in the same order as the importer.
        constexpr const char *labels[]={"Etymology","Pronunciation","Headword","Synonyms","Antonyms"};
        unsigned senses=0, remaining=compact ? 0 : c.word();
        while (compact || remaining) {
            unsigned kind=c.byte(), depth=0, level=0;
            unsigned tag=kind;
            View text,path,number;
            std::string ordinal;
            if (compact) {
                if (!kind) break;
                require(kind<=8);
                if (kind>3) kind=1;
                depth=kind-1;
                if (kind==2) { path="#"; ordinal=std::to_string(++senses); number=ordinal; }
                if (kind==3) path="#:";
                text=c.terminated();
            } else {
                --remaining;
                depth=c.byte();
                level=c.byte();
                require((kind==0 || kind==2 || kind==3) && c.word()==1);
                c.zeros(3);
                text=c.field();
                c.zeros(21);
                path=c.field();
                number=c.field();
                c.zeros(1);
            }
            require(budget--);
            Json span={{"kind","text"},{"role","normal"},{"text",text},{"target",""},{"trail",""},
                {"language",""},{"classes",""},{"direction",""},{"explanation",""},{"foreground",nullptr},
                {"bold",false},{"italic",false},{"code",false},{"small",false},{"superscript",false},
                {"subscript",false},{"strike",false},{"underline",false}};
            auto &target=compact && tag>=4 ? extras[tag-4] : blocks;
            target.push_back({{"kind",kind==2?"definition":kind==3?"example":"paragraph"},
                {"depth",depth},{"level",level},{"path",path},{"number",number},{"spans",Json::array({span})}});
        }
        indices.push_back(sections.size());
        sections.push_back({{"level",3},{"title",heading},{"anchor",""},{"anchor_fallback",""},{"blocks",std::move(blocks)}});
        for (size_t j=0; j<std::size(extras); ++j) if (!extras[j].empty()) {
            indices.push_back(sections.size());
            sections.push_back({{"level",4},{"title",labels[j]},{"anchor",""},{"anchor_fallback",""},{"blocks",std::move(extras[j])}});
        }
    }
    require(!sections.empty());
    if (!compact) c.zeros(20);
    require(c.bytes.empty());
    return {{"title",title},{"kind","language"},{"language_code",h.code},{"language",h.language},
        {"sections",std::move(sections)},{"display_title",Json::array()},{"preamble_spans",Json::array()},
        {"media",Json::array()},{"references",Json::array()},{"redirect",nullptr},{"alias",nullptr},
        {"organization",{{"lexemes",Json::array()},{"other_sections",std::move(indices)}}}};
}

// A canonical base-128 length follows the title terminator.
struct Row {
    const char *start;
    uint32_t keySize, dataSize;
    View title() const { return {start,keySize}; }
    View payload() const {
        unsigned prefix=(std::bit_width(dataSize)+6)/7;
        return {start+keySize+1+prefix,dataSize};
    }
};
struct Blob {
    void *data;
    size_t size;
    Header meta;
    std::vector<Row> rows;
    explicit Blob(const fs::path &path) {
        int fd=open(path.c_str(),O_RDONLY);
        if (fd<0) throw std::runtime_error("Cannot open dictionary");
        struct stat st{};
        size=fstat(fd,&st)==0 && S_ISREG(st.st_mode) ? st.st_size : 0;
        data=mmap(nullptr,size,PROT_READ,MAP_PRIVATE,fd,0);
        close(fd);
        if (data==MAP_FAILED) throw std::runtime_error("Cannot map dictionary");
    }
    Blob(const Blob&)=delete;
    ~Blob() { munmap(data,size); }
    Cursor read() {
        Cursor c{{static_cast<char*>(data),size}};
        meta=header(c);
        return c;
    }
    void index() {
        Cursor c=read();
        while (!c.bytes.empty()) {
            View title=c.name();
            require(rows.empty() || rows.back().title()<title);
            rows.push_back({title.data(),uint32_t(title.size()),uint32_t(c.record().size())});
        }
        require(!rows.empty());
    }
};
struct dict_handle {
    fs::path root;
    std::unique_ptr<Blob> selected;
    char error[256]{};
};

template<class F> static dict_status run(dict_handle *h, F f) {
    if (!h) return DICT_INVALID_ARGUMENT;
    h->error[0]=0;
    try { return f(); }
    catch (const std::bad_alloc&) { return DICT_OUT_OF_MEMORY; }
    catch (const std::exception &e) {
        snprintf(h->error,sizeof h->error,"%s",e.what());
        return dynamic_cast<const std::invalid_argument*>(&e) ? DICT_INVALID_ARGUMENT : DICT_IO_ERROR;
    } catch (...) { return DICT_INTERNAL_ERROR; }
}
static dict_status output(dict_buffer *out, const Json &json) {
    require(out);
    auto s=json.dump();
    auto p=new uint8_t[s.size()];
    memcpy(p,s.data(),s.size());
    *out={p,s.size()};
    return DICT_OK;
}
uint32_t dict_abi_version() { return DICT_ABI_VERSION; }
dict_status dict_open(const char *root,size_t n,dict_handle **out) {
    if (!out || !root || !n) return DICT_INVALID_ARGUMENT;
    *out=nullptr;
    try {
        auto h=std::make_unique<dict_handle>();
        h->root=fs::path(View(root,n))/"languages";
        *out=h.release();
        return DICT_OK;
    } catch (...) { return DICT_IO_ERROR; }
}
void dict_close(dict_handle *h) { delete h; }
dict_status dict_validate_record(dict_handle *h,const uint8_t *p,size_t n,const char *t,size_t m,const uint8_t *b,size_t l) {
    return run(h,[&] {
        require(p && t && b && n<=2*MiB+11 && m && m<=MiB && l<=64*MiB);
        Cursor c{{(const char*)p,n}};
        auto meta=header(c);
        require(c.bytes.empty() && !memchr(t,0,m));
        entry(meta,{t,m},{{(const char*)b,l}}).dump();
        return DICT_OK;
    });
}
dict_status dict_languages_json(dict_handle *h,dict_buffer *out) {
    return run(h,[&] {
        std::vector<std::string> names;
        for (auto &d:fs::directory_iterator(h->root)) if (d.path().extension()==".wikblb") {
            Blob b(d.path());
            b.read();
            names.emplace_back(b.meta.language);
        }
        std::sort(names.begin(),names.end());
        return output(out,{{"schema","dict.languages.v1"},{"languages",names}});
    });
}
dict_status dict_select(dict_handle *h,const char *lang,size_t n,const char *kind,size_t k) {
    return run(h,[&] {
        require(lang && kind && View(kind,k)=="language");
        for (auto &d:fs::directory_iterator(h->root)) if (d.path().extension()==".wikblb") {
            auto b=std::make_unique<Blob>(d.path());
            b->read();
            if (b->meta.language!=View(lang,n)) continue;
            b->index();
            h->selected=std::move(b);
            return DICT_OK;
        }
        return DICT_NOT_FOUND;
    });
}
dict_status dict_stats_json(dict_handle *h,dict_buffer *out) {
    return run(h,[&] {
        require(h->selected!=nullptr);
        auto &b=*h->selected;
        return output(out,{{"schema","dict.stats.v1"},{"language",b.meta.language},{"kind","language"},
            {"records",b.rows.size()},{"index_bytes",b.rows.size()*sizeof(Row)},
            {"index_heap_bytes",b.rows.capacity()*sizeof(Row)},{"cache_map_bytes",b.size}});
    });
}
static dict_status results(dict_handle *h,const char *q,size_t n,bool search,size_t limit,size_t offset,dict_buffer *out) {
    return run(h,[&] {
        require(h->selected && q && (search || n));
        auto &b=*h->selected;
        View query(q,n);
        auto first=std::lower_bound(b.rows.begin(),b.rows.end(),query,[](Row r,View v){return r.title()<v;});
        size_t count=0;
        Json matches=Json::array(), entries=Json::array();
        if (search) {
            auto end=std::partition_point(first,b.rows.end(),[&](Row r){return r.title().starts_with(query);});
            count=end-first;
            for (size_t i=offset; i<count && i-offset<limit; ++i) matches.push_back({{"title",first[i].title()}});
        } else if (first!=b.rows.end() && first->title()==query) {
            count=1;
            entries.push_back(entry(b.meta,query,{first->payload()}));
        }
        output(out,{{"schema","dict.results.v1"},{"operation",search?"search":"lookup"},
            {"match_mode",search?"exact-utf8-prefix":"exact-utf8"},{"query",query},{"kind","language"},
            {"language",b.meta.language},{"record_count",b.rows.size()},{"total_matches",count},{"offset",offset},
            {"has_more",search && offset<count && count-offset>limit},{"matches",std::move(matches)},{"entries",std::move(entries)}});
        return !search && !count ? DICT_NOT_FOUND : DICT_OK;
    });
}
dict_status dict_search_json(dict_handle *h,const char *q,size_t n,size_t limit,size_t offset,dict_buffer *out) {
    return results(h,q,n,true,limit,offset,out);
}
dict_status dict_lookup_json(dict_handle *h,const char *q,size_t n,dict_buffer *out) {
    return results(h,q,n,false,1,0,out);
}
dict_status dict_random_json(dict_handle *h,dict_buffer *out) {
    return run(h,[&] {
        require(h->selected!=nullptr);
        auto &rows=h->selected->rows;
        std::random_device rng;
        View title=rows[std::uniform_int_distribution<size_t>(0,rows.size()-1)(rng)].title();
        return dict_lookup_json(h,title.data(),title.size(),out);
    });
}
void dict_buffer_free(dict_handle *,dict_buffer *b) {
    if (b) { delete[] b->data; *b={}; }
}
const char *dict_last_error(const dict_handle *h,size_t *len) {
    auto s=h?h->error:"Invalid handle";
    if (len) *len=strlen(s);
    return s;
}
const char *dict_status_name(dict_status status) {
    static const char *names[]={"ok","not_found","invalid_argument","io_error","out_of_memory","internal_error"};
    return unsigned(status)<6?names[status]:"unknown";
}
