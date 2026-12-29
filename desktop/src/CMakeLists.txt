cmake_minimum_required(VERSION 3.21)
project(DictQt VERSION 0.1.0 LANGUAGES CXX)

find_package(Qt6 6.8 REQUIRED COMPONENTS Core Gui GuiPrivate Widgets Concurrent Network Multimedia Svg)
qt_standard_project_setup()

add_library(wikidict-product STATIC
    DictApi.cpp
    LearningStore.cpp
    MainWindow.cpp
    LibraryDialog.cpp
    LibraryStore.cpp
    MediaPanel.cpp
    InlineVectorImages.hpp
    InlineAudioControls.hpp
)
add_executable(wikidict-gui main.cpp)
qt_add_resources(wikidict-gui launcher PREFIX "/" FILES wikidict.svg)
target_compile_features(wikidict-gui PRIVATE cxx_std_20)
target_compile_options(wikidict-gui PRIVATE -Wall -Wextra -Wpedantic)
target_include_directories(wikidict-gui PRIVATE "${WIKIDICT_CORE}/renderer/src/ffi")

find_package(nlohmann_json 3.11 REQUIRED)
add_library(dictffi SHARED "${WIKIDICT_CORE}/renderer/src/ffi/reader.cpp")
target_compile_features(dictffi PRIVATE cxx_std_20)
target_link_libraries(dictffi PRIVATE nlohmann_json::nlohmann_json)
target_compile_features(wikidict-product PRIVATE cxx_std_20)
target_compile_options(wikidict-product PRIVATE -Wall -Wextra -Wpedantic)
target_compile_definitions(wikidict-product PRIVATE wikidict_gui_EXPORTS)
target_include_directories(wikidict-product PRIVATE "${WIKIDICT_CORE}/renderer/src/ffi")
set_target_properties(wikidict-product PROPERTIES
    POSITION_INDEPENDENT_CODE ON
    CXX_VISIBILITY_PRESET hidden
    VISIBILITY_INLINES_HIDDEN YES
)
target_link_libraries(wikidict-product PRIVATE Qt6::Core Qt6::Gui Qt6::GuiPrivate Qt6::Widgets Qt6::Concurrent Qt6::Network Qt6::Multimedia Qt6::Svg dictffi)

target_link_libraries(wikidict-gui PRIVATE wikidict-product Qt6::Core Qt6::Gui Qt6::GuiPrivate Qt6::Widgets Qt6::Concurrent Qt6::Network Qt6::Multimedia Qt6::Svg dictffi)

set_target_properties(wikidict-gui PROPERTIES INSTALL_RPATH "$ORIGIN/../lib")
install(TARGETS dictffi wikidict-gui LIBRARY DESTINATION lib RUNTIME DESTINATION bin)
