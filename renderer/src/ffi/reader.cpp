#include "dict.h"
#include "index.hpp"
#include <optional>
#include <nlohmann/json.hpp>
#include <algorithm>
#include <bit>
#include <filesystem>
#include <fcntl.h>
#include <memory>
#include <random>
#include <queue>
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
    const auto marker=c.take(9);
    require(marker=="WIKBLB08\1" || marker=="WIKBLB09\1");
    return {c.name(),c.name()};
}

extern "C" unsigned char *wd_render(const char *, size_t, size_t *);
extern "C" void wd_free(unsigned char *, size_t);

static Json entry(Header h, View title, Cursor c) {
    size_t n = 0;
    auto *data = wd_render(c.bytes.data(), c.bytes.size(), &n);
    require(data != nullptr);
    const auto release = [n](unsigned char *p){ wd_free(p,n); };
    std::unique_ptr<unsigned char, decltype(release)> buffer(data, release);
    return {{"title",title},{"kind","language"},{"language_code",h.code},{"language",h.language},
            {"sections",Json::parse(data,data+n)}};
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
    std::string edition, qualified;
    std::vector<Row> rows;
    std::optional<wikiblob::Index> mapped;
    size_t count() const { return mapped ? mapped->size() : rows.size(); }
    View title(size_t i) const { return mapped ? mapped->title(i) : rows[i].title(); }
    Json lookup(size_t i) const {
        if (!mapped) return entry(meta,title(i),{rows[i].payload()});
        auto record=mapped->readRecord(i);
        return entry(meta,title(i),{record});
    }
    template<class Before> size_t boundary(size_t first, Before before) const {
        size_t end=count();
        while (first<end) {
            size_t mid=first+(end-first)/2;
            if (before(title(mid))) first=mid+1;
            else end=mid;
        }
        return first;
    }
    explicit Blob(const fs::path &path) {
        // The installer names a colliding edition <heading hash>.<source>.wikblb.
        const auto stem=path.stem().string();
        if (stem.size()>65 && stem[64]=='.' &&
            stem.find_first_not_of("0123456789abcdef")==64 &&
            stem.find_first_not_of("abcdefghijklmnopqrstuvwxyz_",65)==std::string::npos)
            edition=stem.substr(65);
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
        if (!edition.empty()) {
            qualified=std::string(meta.language)+" → "+edition;
            meta.language=qualified;
        }
        return c;
    }
    void index() {
        Cursor c=read();
        View file{static_cast<char*>(data),size};
        if (file.starts_with("WIKBLB09")) {
            mapped.emplace(file,size-c.bytes.size());
            return;
        }
        while (!c.bytes.empty()) {
            View title=c.name();
            require(rows.empty() || rows.back().title()<title);
            rows.push_back({title.data(),uint32_t(title.size()),uint32_t(c.record().size())});
        }
        require(!rows.empty());
    }
};
// Dataset selection is built privately, then shared immutably by cloned
// handles. The per-handle error buffer and selection pointer remain local.
struct Dataset {
    std::vector<std::unique_ptr<const Blob>> selected;
    size_t records = 0;
};
struct dict_handle {
    fs::path root;
    std::shared_ptr<const Dataset> dataset;
    char error[256]{};
};

struct SearchCanceled {};
struct CancelCheck {
    dict_cancel_fn callback = nullptr;
    void *context = nullptr;
    void check() const {
        if (callback && callback(context)) throw SearchCanceled{};
    }
};

template<class F> static dict_status run(dict_handle *h, F f) {
    if (!h) return DICT_INVALID_ARGUMENT;
    h->error[0]=0;
    try { return f(); }
    catch (const SearchCanceled&) { return DICT_CANCELED; }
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
dict_status dict_clone(const dict_handle *source,dict_handle **out) {
    if (!out) return DICT_INVALID_ARGUMENT;
    *out=nullptr;
    if (!source) return DICT_INVALID_ARGUMENT;
    try {
        auto h=std::make_unique<dict_handle>();
        h->root=source->root;
        h->dataset=source->dataset;
        *out=h.release();
        return DICT_OK;
    } catch (const std::bad_alloc&) { return DICT_OUT_OF_MEMORY; }
      catch (...) { return DICT_INTERNAL_ERROR; }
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
        require(lang && kind);
        bool all = View(kind,k) == "library";
        require(all || View(kind,k) == "language");
        auto dataset=std::make_shared<Dataset>();
        for (auto &d : fs::directory_iterator(h->root)) {
            if (d.path().extension() != ".wikblb") continue;
            auto b = std::make_unique<Blob>(d.path());
            if (!all) {
                b->read();
                if (b->meta.language != View(lang,n)) continue;
            }
            b->index();
            dataset->records += b->count();
            dataset->selected.push_back(std::move(b));
            if (!all) break;
        }
        if (dataset->selected.empty()) return DICT_NOT_FOUND;
        h->dataset = std::move(dataset);
        return DICT_OK;
    });
}
static View language(const dict_handle *h) {
    return h->dataset && h->dataset->selected.size()==1 ? h->dataset->selected.front()->meta.language : View{};
}
dict_status dict_stats_json(dict_handle *h,dict_buffer *out) {
    return run(h,[&] {
        require(h->dataset && !h->dataset->selected.empty());
        size_t capacity=0, bytes=0, indexBytes=0;
        for (const auto &b : h->dataset->selected) {
            capacity+=b->rows.capacity();
            indexBytes+=b->mapped ? b->mapped->bytes() : b->count()*sizeof(Row);
            bytes+=b->size;
        }
        return output(out,{{"schema","dict.stats.v1"},{"language",language(h)},{"kind","language"},
            {"records",h->dataset->records},{"index_bytes",indexBytes},
            {"index_heap_bytes",capacity*sizeof(Row)},{"cache_map_bytes",bytes}});
    });
}

// Keep one cursor per prefix range. Only materialize the requested page.
struct PrefixRange {
    const Blob *blob;
    size_t row,end;
    View key;
    bool operator<(const PrefixRange &other) const {
        if (key!=other.key) return key>other.key;
        return blob->meta.language>other.blob->meta.language;
    }
};

// Search the sorted titles as a trie. Reuse edit rows for shared UTF-8 prefixes
// and skip a whole range when no suffix can bring it back within two edits.
static size_t closest(dict_handle *h, View query, size_t limit, size_t offset, Json &matches, CancelCheck cancel) {
    auto letter = [](View &text) {
        size_t end=1;
        while (end<text.size() && (text[end]&0xc0)==0x80) ++end;
        View c=text.substr(0,end);
        text.remove_prefix(end);
        return c;
    };
    std::vector<View> word;
    while (!query.empty() && word.size()<64) word.push_back(letter(query));
    if (!query.empty() || word.empty()) return 0;
    const int n=word.size(), radius=n<=3 ? 1 : 2;
    std::vector<std::vector<int>> dp(n+radius+1,std::vector<int>(n+1,radius+1));
    for (int j=0;j<=n;++j) dp[0][j]=j;
    using Match=std::tuple<int,View,View>;
    std::priority_queue<Match> best;
    const size_t records=h->dataset->records;
    // No page can exist beyond the dataset. Bound the mathematical
    // offset+limit sum without overflow, and count-only queries retain none.
    const size_t retain=limit && offset<records ? offset+std::min(limit,records-offset) : 0;
    size_t count=0;
    for (const auto &b : h->dataset->selected) {
        cancel.check();
        std::vector<View> path;
        for (size_t i=0;i<b->count();) {
            cancel.check();
            auto title=b->title(i++);
            View rest=title;
            size_t shared=0;
            while (shared<path.size() && rest.starts_with(path[shared])) {
                rest.remove_prefix(path[shared++].size());
            }
            path.resize(shared);
            bool skip=false;
            while (!rest.empty()) {
                const int d=path.size()+1;
                if (d>n+radius) { skip=true; break; }
                auto c=letter(rest);
                path.push_back(c);
                auto &row=dp[d];
                int low=row[0]=d;
                for (int j=std::max(1,d-radius);j<=std::min(n,d+radius);++j) {
                    row[j]=std::min({row[j-1]+1,dp[d-1][j]+1,dp[d-1][j-1]+(c!=word[j-1])});
                    if (d>1 && j>1 && c==word[j-2] && path[d-2]==word[j-1])
                        row[j]=std::min(row[j],dp[d-2][j-2]+1);
                    low=std::min(low,row[j]);
                }
                if (low>radius) { skip=true; break; }
            }
            if (skip) {
                auto prefix=title.substr(0,title.size()-rest.size());
                if (i<b->count() && b->title(i).starts_with(prefix))
                    i=b->boundary(i,[&](View key){return key.starts_with(prefix);});
                continue;
            }
            const int score=dp[path.size()][n];
            if (score<=radius) {
                ++count;
                if (retain) {
                    best.emplace(score,title,b->meta.language);
                    if (best.size()>retain) best.pop();
                }
            }
        }
    }
    while (best.size()>offset) {
        cancel.check();
        auto [score,title,language]=best.top();
        matches.push_back({{"title",title},{"language",language},{"distance",score}});
        best.pop();
    }
    std::reverse(matches.begin(),matches.end());
    return count;
}

static dict_status results(dict_handle *h,const char *q,size_t n,bool search,size_t limit,size_t offset,
                           dict_buffer *out, const Blob *only=nullptr, CancelCheck cancel={}) {
    return run(h,[&] {
        require(h->dataset && !h->dataset->selected.empty() && q && (search || n) && out);
        cancel.check();
        View query(q,n);
        size_t count=0;
        Json matches=Json::array(), entries=Json::array();
        std::priority_queue<PrefixRange> ranges;
        for (const auto &b : h->dataset->selected) {
            cancel.check();
            if (only && b.get()!=only) continue;
            size_t first=n ? b->boundary(0,[&](View key){return key<query;}) : 0;
            if (first==b->count()) continue;
            auto key=b->title(first);
            if (search) {
                if (!key.starts_with(query)) continue;
                size_t end=n ? b->boundary(first+1,[&](View v){return v.starts_with(query);}) : b->count();
                count+=end-first;
                ranges.push({b.get(),first,end,key});
            } else if (key==query) {
                ++count;
                entries.push_back(b->lookup(first));
                if (!b->edition.empty()) entries.back()["edition"]=b->edition;
            }
        }
        size_t skip=offset;
        while (!ranges.empty() && matches.size()<limit) {
            cancel.check();
            auto range=ranges.top();
            ranges.pop();
            if (skip) --skip;
            else matches.push_back({{"title",range.key},{"language",range.blob->meta.language}});
            if (++range.row!=range.end) {
                range.key=range.blob->title(range.row);
                ranges.push(range);
            }
        }
        const bool suggest = search && count==0 && n;
        if (suggest) count=closest(h,query,limit,offset,matches,cancel);
        cancel.check();
        output(out,{{"schema","dict.results.v1"},{"operation",search?"search":"lookup"},
            {"match_mode",suggest?"edit-distance":search?"exact-utf8-prefix":"exact-utf8"},{"query",query},{"kind","language"},
            {"language",language(h)},{"record_count",h->dataset->records},{"total_matches",count},{"offset",offset},
            {"has_more",search && offset<count && count-offset>limit},{"matches",std::move(matches)},{"entries",std::move(entries)}});
        return !search && !count ? DICT_NOT_FOUND : DICT_OK;
    });
}
dict_status dict_search_json(dict_handle *h,const char *q,size_t n,size_t limit,size_t offset,dict_buffer *out) {
    return results(h,q,n,true,limit,offset,out);
}
dict_status dict_search_cancelable_json(dict_handle *h,const char *q,size_t n,size_t limit,size_t offset,
                                        dict_cancel_fn callback,void *context,dict_buffer *out) {
    return results(h,q,n,true,limit,offset,out,nullptr,{callback,context});
}
dict_status dict_lookup_json(dict_handle *h,const char *q,size_t n,dict_buffer *out) {
    return results(h,q,n,false,1,0,out);
}
dict_status dict_random_json(dict_handle *h,dict_buffer *out) {
    return run(h,[&] {
        require(h->dataset && h->dataset->records!=0);
        std::random_device rng;
        auto index=std::uniform_int_distribution<size_t>(0,h->dataset->records-1)(rng);
        for (const auto &b : h->dataset->selected) {
            if (index<b->count()) {
                auto title=b->title(index);
                return results(h,title.data(),title.size(),false,1,0,out,b.get());
            }
            index-=b->count();
        }
        return DICT_NOT_FOUND;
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
    static const char *names[]={"ok","not_found","invalid_argument","io_error","out_of_memory","internal_error","canceled"};
    return unsigned(status)<7?names[status]:"unknown";
}
