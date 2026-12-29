// Compare an indexed member with its new streamed Blood compilation.
// Output three size-prefixed compressed columns followed by counts.
#include "../renderer/src/ffi/index.hpp"
#include <array>
#include <fstream>
#include <iostream>
#include <string>
using namespace std;
using View = string_view;
void check(bool ok){ if(!ok) throw runtime_error("Unaligned WikiBlob update"); }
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
    void emit(){
        flush();check(packed.size()<=UINT32_MAX);
        cout<<word(packed.size())<<packed;
    }
};
uint8_t tag(View &data) {
    check(!data.empty());
    uint8_t t=data.front();data.remove_prefix(1);return t;
}
void build(View file) {
    ios::sync_with_stdio(false);cin.tie(nullptr);
    check(file.starts_with("WIKBLB09\1"));
    View rest=file.substr(9);field(rest);field(rest);
    auto head=file.size()-rest.size();
    string record(head,0);
    check(bool(cin.read(record.data(),head)));
    record[7]='9';
    check(record==file.substr(0,head));
    wikiblob::Index idx(file,head);
    Stream map,other,links;
    string block,title;
    uint32_t sections=0,extras=0,parents=0,rel=0;
    bool etymology=false;
    for(size_t i=0;i<idx.size();++i){
        idx.verifyRow(i);
        if(idx.first(i))idx.unpack(i,block);
        auto old=idx.record(i,block);
        old.remove_prefix(4);
        check(bool(getline(cin,title,'\0')) && title==idx.title(i));
        uint32_t size=0;
        for(unsigned shift=0;;shift+=7){
            int b=cin.get();check(b>=0 && shift<28);
            size|=uint32_t(b&127)<<shift;
            if(b<128)break;
        }
        check(size>=4 && size<=64<<20);
        record.resize(size);
        check(bool(cin.read(record.data(),size)) && record.starts_with("KAI1"));
        View row(record);row.remove_prefix(4);
        while(!old.empty()){
            ++sections;
            check(field(old)==field(row));
            auto original=old;
            uint8_t parent=0;
            for(;;){
                uint8_t t=tag(old);check(t<16);
                map.raw+=char(t);
                if(!t)break;
                auto v=field(old);
                if(t==15){
                    parents|=1u<<parent;
                    if(!parent || parent==4){links.put(v);++rel;}
                } else parent=t;
                if(t==4)etymology=true;
            }
            if(map.raw.size()>=131072)map.flush();
            string text;
            uint32_t count=0;
            while(auto t=tag(row)){
                check(t<=16);
                auto v=field(row);
                if(t==16){++count;text+=v;}
                else check(tag(original)==t && field(original)==v);
            }
            check(!tag(original) && original.data()==old.data());
            if(count){extras+=count;other.raw+=word(sections)+word(count);other.put(text);}
        }
        check(row.empty());
    }
    check(cin.peek()==EOF);
    if(extras)other.put(word(0));
    if(!etymology){links={};rel=0;}
    map.emit();other.emit();links.emit();
    cout<<word(idx.size())<<word(sections)<<word(extras)<<word(parents)<<word(rel);
}
int main(int argc,char **argv) {
    if(argc!=4)return 2;
    ifstream file(argv[1],ios::binary);
    string data(stoull(argv[3]),0);
    check(bool(file.seekg(stoull(argv[2])).read(data.data(),data.size())));
    build(data);
}
