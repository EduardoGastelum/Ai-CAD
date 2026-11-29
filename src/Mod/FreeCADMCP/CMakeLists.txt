set(mcp_root "${PROJECT_SOURCE_DIR}/extras/freecad-mcp")
set(mcp_source "${mcp_root}/addon/FreeCADMCP")
set(mcp_build_dir "${CMAKE_BINARY_DIR}/Mod/FreeCADMCP")

file(GLOB_RECURSE mcp_files CONFIGURE_DEPENDS
    RELATIVE "${mcp_source}"
    "${mcp_source}/*.py"
    "${mcp_source}/*.svg"
)
foreach(mcp_file IN LISTS mcp_files)
    configure_file("${mcp_source}/${mcp_file}" "${mcp_build_dir}/${mcp_file}" COPYONLY)
endforeach()

configure_file("${mcp_root}/LICENSE" "${mcp_build_dir}/LICENSE" COPYONLY)

install(DIRECTORY "${mcp_source}/" DESTINATION Mod/FreeCADMCP
    FILES_MATCHING PATTERN "*.py" PATTERN "*.svg" PATTERN "__pycache__" EXCLUDE
)
install(FILES "${mcp_root}/LICENSE" DESTINATION Mod/FreeCADMCP)
