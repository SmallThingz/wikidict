// Repackage one verified edition for range downloads, keeping the original
// catalog order. Build with c++ -std=c++20 -O3 sections.cpp -lz -lcrypto.
#include "../renderer/src/ffi/index.hpp"
#include <array>
#include <fstream>
#include <iostream>
#include <openssl/sha.h>
#include <vector>
using namespace std;
using View=string_view;
void check(bool ok){ if(!ok) throw runtime_error("Invalid edition or catalog"); }
string hashOf(View data) {
    string result(SHA256_DIGEST_LENGTH,0);
    SHA256((const unsigned char*)data.data(),data.size(),(unsigned char*)result.data());
    return result;
}
string hexOf(View bytes){
    string out;
    for(unsigned char b:bytes) {
        out+="0123456789abcdef"[b>>4];
        out+="0123456789abcdef"[b&15];
    }
    return out;
}
string word(uint32_t n){return {char(n),char(n>>8),char(n>>16),char(n>>24)};}
View field(View &v){
    auto n=v.find('\0');check(n!=View::npos);
    auto s=v.substr(0,n+1);v.remove_prefix(n+1);return s;
}
struct Stream {
    string raw,packed;
    void flush(){
        if(raw.empty())return;
        uLongf n=compressBound(raw.size());
        string block(n,0);
        check(compress2((Bytef*)block.data(),&n,(Bytef*)raw.data(),raw.size(),4)==Z_OK);
        packed+=word(n)+word(raw.size());
        packed.append(block.data(),n);
        raw.clear();
    }
    void put(View s){
        raw+=s;
        if(raw.size()>=131072)flush();
    }
};
void split(View file,ostream &out,string line,ostream &catalog){
    View rest=file;
    check(rest.starts_with("WIKBLB09\1"));
    rest.remove_prefix(9);field(rest);field(rest);
    const auto head=file.size()-rest.size();
    wikiblob::Index index(file,head);
    array<Stream,16> streams;
    auto &core=streams[0];
    core.put(file.substr(0,head));core.put(word(index.size()));
    string block;
    for(size_t i=0;i<index.size();++i){
        index.verifyRow(i);
        if(index.first(i))index.unpack(i,block);
        auto row=index.record(i,block);
        row.remove_prefix(4);
        core.put(index.title(i));core.raw.push_back(0);
        while(!row.empty()){
            auto label=field(row);check(label.size()>1);
            core.put(label);
            for(;;){
                check(!row.empty());
                auto tag=(unsigned char)row.front();
                row.remove_prefix(1);
                core.raw.push_back(tag);
                if(!tag)break;
                check(tag<16);
                (tag<3?core:streams[tag]).put(field(row));
            }
        }
        core.raw.push_back(0);
    }
    string header;
    for(auto &s:streams){
        s.flush();
        if(&s==&streams[1]||&s==&streams[2])continue;
        check(s.packed.size()<=UINT32_MAX);
        header+=word(s.packed.size())+hashOf(s.packed);
    }
    check(header.size()==504);
    catalog<<line<<'\t'<<out.tellp()<<'\t'<<hexOf(hashOf(header))<<'\n';
    out<<header;
    for(auto &s:streams)out<<s.packed;
    check(out.good() && catalog.good());
}
int main(int argc,char **argv){
    if(argc!=3)return 2;
    string filename=argv[1],line;
    ifstream file(filename,ios::binary);
    ifstream list(argv[2]);
    auto name=filename.substr(filename.rfind('/')+1);
    auto stem=name.substr(0,name.size()-4);
    ofstream out(stem+".sections",ios::binary),catalog(stem+".tsv");
    out.exceptions(ios::badbit|ios::failbit);catalog.exceptions(ios::badbit|ios::failbit);
    while(getline(list,line)){
        if(!line.starts_with(name+"\t")) continue;
        auto fields=View(line).substr(name.size()+1);
        auto next=[&](){auto i=fields.find('\t');check(i!=View::npos);string x(fields.substr(0,i));fields.remove_prefix(i+1);return x;};
        auto pos=stoull(next()),length=stoull(next());
        check(length==stoull(next()) && length<=UINT32_MAX);
        string data(length,0);
        check(bool(file.seekg(pos).read(data.data(),length)));
        check(hexOf(hashOf(data))==next());
        split(data,out,line,catalog);
    }
    check(out.tellp()>0);
    out.close();catalog.close();
}
