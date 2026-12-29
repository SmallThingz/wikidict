find_package(Qt6 6.8 REQUIRED COMPONENTS Widgets Concurrent Network Svg)
find_package(nlohmann_json 3.11 REQUIRED)
qt_standard_project_setup()

set(SMALLTHINGZ_UI "${WIKIDICT_CORE}/../ui" CACHE PATH "SmallThingz/ui checkout")
add_subdirectory("${SMALLTHINGZ_UI}/qt" shared-ui)

add_library(dictffi STATIC "${WIKIDICT_CORE}/renderer/src/ffi/reader.cpp")
target_compile_features(dictffi PRIVATE cxx_std_20)
target_link_libraries(dictffi PRIVATE nlohmann_json::nlohmann_json)
target_include_directories(dictffi PUBLIC "${WIKIDICT_CORE}/renderer/src/ffi")

qt_add_executable(wikidict-gui main.cpp MainWindow.cpp DictApi.cpp LearningStore.cpp LibraryDialog.cpp LibraryStore.cpp)
qt_add_resources(wikidict-gui launcher PREFIX "/" FILES wikidict.svg)
target_compile_features(wikidict-gui PRIVATE cxx_std_20)
target_compile_options(wikidict-gui PRIVATE -Wall -Wextra -Wpedantic)
target_link_libraries(wikidict-gui PRIVATE SmallThingz::Widgets Qt6::Concurrent Qt6::Network Qt6::Svg dictffi)
install(TARGETS wikidict-gui RUNTIME DESTINATION bin)
