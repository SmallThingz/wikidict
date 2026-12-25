// Stream one edition's native diagnostic logs into a sorted capture plan.
// A request is a hint only. The normal capture tools authenticate each response.
// Build with c++ -std=c++20 -O2 metadata_requests.cpp -o metadata-requests
// Usage: metadata-requests WIKI YYYYMMDD NEW_DIRECTORY < worker.log
#include <algorithm>
#include <array>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <set>
#include <string>
#include <string_view>

namespace fs = std::filesystem;
using View = std::string_view;
using std::string;

static bool digits(View s) {
    return !s.empty() && s.find_first_not_of("0123456789") == View::npos;
}
static bool key(View s) {
    return !s.empty() && s.size() <= 256 && s.front() != '-' &&
        s.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_:.") == View::npos;
}
static bool entity(View s) {
    if (s.size() < 2 || s.size() > 64 || s[1] == '0') return false;
    auto split = s.find('-');
    if (split == View::npos) return View("QPL").find(s.front()) != View::npos && digits(s.substr(1));
    return s.front() == 'L' && split + 2 < s.size() && digits(s.substr(1,split-1)) &&
        (s[split+1] == 'S' || s[split+1] == 'F') && s[split+2] != '0' && digits(s.substr(split+2));
}
struct Plan {
    std::map<string, std::set<string>> groups;
    size_t requests = 0, unique = 0, invalid = 0, bytes = 0;
    void add(View group, View value) {
        ++requests;
        if (value.empty() || value.size() > 4096 || value.front() == '-' ||
            std::any_of(value.begin(),value.end(),[](unsigned char c){return c < 32 || c == 127;})) {
            ++invalid;
            return;
        }
        if (groups[string(group)].emplace(value).second) {
            bytes += value.size();
            if (++unique > 100000 || bytes > 16*1024*1024) throw std::runtime_error("request capacity exceeded");
        }
    }
    void parse(View line) {
        if (!line.starts_with("pid=")) return;
        auto space = line.find(' ');
        if (space == View::npos || !digits(line.substr(4,space-4))) return;
        line.remove_prefix(space+1);
        if (line.starts_with("warning: ")) line.remove_prefix(9);
        static constexpr std::pair<View,View> prefixes[] = {
            {"file metadata missing: title=", "files"},
            {"file metadata snapshot unavailable: title=", "files"},
            {"Commons data snapshot missing: title=", "commons"},
            {"Wikibase page-link snapshot missing title=", "page-links"},
            {"Wikibase entity snapshot missing entity=", "entities"},
            {"Wikibase entity-term snapshot missing entity=", "entities"},
            {"Wikibase entity-text snapshot missing entity=", "entities"},
            {"Wikibase sitelink snapshot missing entity=", "sitelinks"},
            {"interface message snapshot unavailable: language=", "messages"},
            {"language name snapshot missing: language=", "names"},
            {"language direction snapshot unavailable: language=", "directions"},
        };
        for (auto [prefix,group] : prefixes) {
            if (!line.starts_with(prefix)) continue;
            auto v = line.substr(prefix.size());
            if (group == "sitelinks") {
                auto p = v.find(" site=");
                if (p == View::npos || !key(v.substr(p+6))) { ++invalid; return; }
                v = v.substr(0,p);
                group = "entities";
            }
            if (group == "entities" && !entity(v)) { ++invalid; return; }
            if (group == "messages") {
                auto p = v.find(" key=");
                if (p == View::npos || !key(v.substr(0,p)) || !key(v.substr(p+5))) { ++invalid; return; }
                add("message-languages",v.substr(0,p));
                v = v.substr(p+5);
            }
            if (group == "names") {
                auto p = v.find(" display=");
                auto q = v.find(" scope=");
                if (p == View::npos || q == View::npos || q <= p+9 ||
                    !key(v.substr(p+9,q-p-9)) || !key(v.substr(q+7))) { ++invalid; return; }
                if (!key(v.substr(0,p))) group = "unresolved-names";
            }
            if (group == "directions" && !key(v)) { ++invalid; return; }
            if (group == "commons") {
                // Commons uses spaces in canonical .tab keys.
                if (v.starts_with("Data:")) v.remove_prefix(5);
                string title(v);
                std::replace(title.begin(), title.end(), '_', ' ');
                add(group, title);
                return;
            }
            add(group,v);
            return;
        }
    }
};
int main(int argc, char **argv) try {
    if (argc != 4 || !key(argv[1]) || View(argv[1]).size() <= 10 || !View(argv[1]).ends_with("wiktionary") ||
        View(argv[2]).size()!=8 || !digits(argv[2])) throw std::runtime_error("expected WIKI YYYYMMDD NEW_DIRECTORY");
    Plan plan;
    std::array<char,65536> line{};
    std::ios::sync_with_stdio(false);
    std::cin.tie(nullptr);
    while (std::cin.getline(line.data(),line.size())) {
        if (std::cin.eof()) throw std::runtime_error("incomplete final log line");
        plan.parse(View(line.data(),std::cin.gcount()-1));
    }
    if (!std::cin.eof() || std::cin.bad()) throw std::runtime_error("read error or oversized line");
    if (plan.invalid) throw std::runtime_error("malformed provider request");
    fs::path root(argv[3]);
    if (!fs::create_directory(root)) throw std::runtime_error("output already exists");
    for (const auto &[group,values] : plan.groups) {
        bool json = group == "entities";
        std::ofstream out;
        out.exceptions(std::ios::badbit | std::ios::failbit);
        out.open(root/(group+(json ? ".json" : ".txt")));
        if (json) out << R"({"schema":"wikidict-wikibase-seeds-v1","reason":"Missing native worker lookups","wiki":")"
                      << argv[1] << R"(","date":")" << argv[2] << R"(","ids":[)";
        for (const auto &v : values) {
            if (!json) out << v << '\n';
            else out << (&v == &*values.begin() ? "" : ",") << '"' << v << '"';
        }
        if (json) out << "]}\n";
        out.close();
        std::cout << group << '=' << values.size() << ' ';
    }
    std::cout << "keys=" << plan.requests << " unique=" << plan.unique << '\n';
} catch (const std::exception &e) {
    std::cerr << e.what() << '\n';
    return 1;
}
