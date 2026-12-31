#include "../renderer/src/ffi/index.hpp"
#include <cassert>
#include <iostream>
#include <random>
#include <vector>

using namespace std;
using wikiblob::Index;

static void word(string &s,uint32_t v) {
    for (unsigned i=0;i<32;i+=8) s.push_back(char(v>>i));
}
static string encode(string_view data) {
    uLongf n=compressBound(data.size());
    string zipped(n,'\0');
    if(compress(reinterpret_cast<Bytef*>(zipped.data()),&n,
                reinterpret_cast<const Bytef*>(data.data()),data.size())!=Z_OK)
        throw runtime_error("Synthetic compression failed");
    zipped.resize(n);
    return zipped;
}
static string blob(const vector<uint32_t> &offsets,string_view zipped) {
    string rows,names,file;
    for (size_t i=0;i<offsets.size();++i) {
        word(rows,names.size());word(rows,0);word(rows,offsets[i]);
        names += "word"+to_string(i); names.push_back('\0');
    }
    word(file,offsets.size());word(file,1);file+=rows;
    const auto start=file.size()+8+names.size();
    word(file,start);word(file,start+zipped.size());file+=names;file+=zipped;
    return file;
}
static void reject(string_view file,size_t i) {
    try { (void)Index(file,0).readRecord(i); }
    catch(const invalid_argument &) { return; }
    throw runtime_error("Invalid synthetic record accepted");
}
int main() {
    mt19937 random(17);
    const size_t sizes[]={4,5,63,4095,65535,65536,65537,130001};
    size_t cases=0;
    for(size_t round=0;round<48;++round) {
        string joined; vector<string> records; vector<uint32_t> offsets;
        for(size_t i=0;i<3+round%5;++i) {
            auto n=sizes[(round+i*3)%8];
            string record(n,'x');
            if(round%2==0) for(auto &v:record) v=char(random());
            record.replace(0,4,"KAI1");
            offsets.push_back(joined.size());joined+=record;records.push_back(record);
        }
        auto file=blob(offsets,encode(joined));Index index(file,0);
        string whole;
        for(size_t i=records.size();i--;) {
            index.unpack(i,whole);
            assert(index.record(i,whole)==records[i]);
            assert(index.readRecord(i)==records[i]); ++cases;
        }
    }
    auto valid=encode("KAI1aKAI1b");
    auto bad=valid;bad.back()^=1;
    reject(blob({0,5},bad),0);
    reject(blob({0,5},valid.substr(0,valid.size()-1)),0);
    reject(blob({0,5},valid+"x"),0);
    reject(blob({0,64u*1024*1024-1},valid),0);
    reject(blob({0},encode("")),0);
    reject(blob({0},encode("NOT1")),0);
    reject(blob({0,5},valid),2);
    string maximum(64u*1024*1024,'x'); maximum.replace(0,4,"KAI1");
    maximum.replace(4,4,"KAI1");
    auto exact=blob({0,4},encode(maximum));
    assert(Index(exact,0).readRecord(0)=="KAI1");
    maximum.push_back('x');
    reject(blob({0,4},encode(maximum)),0);
    cout<<"synthetic_records="<<cases<<" corruption_cases=8 exact_limit=pass\n";
}
