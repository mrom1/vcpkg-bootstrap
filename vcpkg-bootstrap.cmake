# SPDX-License-Identifier: MIT
# vcpkg-bootstrap — https://github.com/mrom1/vcpkg-bootstrap
#
# Makes vcpkg available before project() and sets it up as the toolchain. Packages then come
# from plain find_package():
#
#   cmake_minimum_required(VERSION 3.24)
#   include(FetchContent)
#   FetchContent_Declare(vcpkg_bootstrap
#     GIT_REPOSITORY https://github.com/mrom1/vcpkg-bootstrap.git
#     GIT_TAG        v1.0.0)
#   # set(VCPKG_BOOTSTRAP_ISOLATED ON)   # optional: vcpkg lives in the build directory
#   FetchContent_MakeAvailable(vcpkg_bootstrap)
#
#   project(myproject CXX)
#   find_package(fmt CONFIG REQUIRED)
#
# Alternatively: include(<path>/vcpkg-bootstrap.cmake) before the first project() call.
#
# Where packages come from (vcpkg has the lowest priority unless asked otherwise):
#   1. vcpkg.json present          vcpkg installs everything listed (vcpkg manifest mode).
#   2. vcpkg_bootstrap_install()   the given ports always come from vcpkg.
#   3. find_package(<Name> ...)    found elsewhere (system, another toolchain, prefix paths) ->
#                                  that one is used. Otherwise a vcpkg port that provides <Name>
#                                  is installed. Not done for find_package(... QUIET) without
#                                  REQUIRED, and not while another dependency provider is active.
#   Packages are installed where vcpkg puts them by default: manifest mode ->
#   ${CMAKE_BINARY_DIR}/vcpkg_installed, classic mode (2, 3) -> <vcpkg root>/installed.
#   Isolated mode therefore keeps vcpkg and all packages inside the build directory.
#
# Option:
#   VCPKG_BOOTSTRAP_ISOLATED  OFF (default): shared vcpkg — ENV{VCPKG_ROOT} (a bundled vcpkg without
#                             ports tree, e.g. Visual Studio's, only if vcpkg.json pins a baseline),
#                             or a per-user cache
#                               Windows:     %LOCALAPPDATA%/vcpkg-bootstrap/vcpkg
#                               Linux/macOS: $XDG_CACHE_HOME/vcpkg-bootstrap/vcpkg
#                                            or ~/.cache/vcpkg-bootstrap/vcpkg
#                             ON: private vcpkg in ${CMAKE_BINARY_DIR}/vcpkg; ENV{VCPKG_ROOT} ignored.
#                             vcpkg's binary cache, registry cache and downloads stay in the build
#                             directory too (${CMAKE_BINARY_DIR}/vcpkg-bootstrap, <vcpkg>/downloads).
#
# Function:
#   vcpkg_bootstrap_install(<port>...)
#     After project(), anywhere in the tree. Ports use vcpkg syntax (fmt, fmt[core]).
#     In manifest mode it does nothing and warns about ports missing from vcpkg.json.
#
# Advanced variables (relative paths are relative to the top-level source directory):
#   VCPKG_BOOTSTRAP_ROOT_DIR     Use this existing vcpkg checkout as-is. Wins over everything.
#   VCPKG_BOOTSTRAP_INSTALL_DIR  Shared mode: manage vcpkg in <dir>/vcpkg instead of the user cache.
#   VCPKG_BOOTSTRAP_REF          Commit/tag to check out in a vcpkg managed by this script.
#   VCPKG_BOOTSTRAP_DISABLE      Do nothing.
#   vcpkg's own variables are respected: VCPKG_MANIFEST_DIR, VCPKG_TARGET_TRIPLET,
#   VCPKG_INSTALLED_DIR, VCPKG_OVERLAY_PORTS, VCPKG_OVERLAY_TRIPLETS, VCPKG_INSTALL_OPTIONS.
#
# vcpkg checkouts this script did not create (ENV{VCPKG_ROOT}, VCPKG_BOOTSTRAP_ROOT_DIR, a vcpkg
# toolchain given by the user) are never modified.
#
# Output:
#   VCPKG_BOOTSTRAP_ROOT  (cache) the vcpkg root in use.

include_guard(GLOBAL)

if(CMAKE_VERSION VERSION_LESS 3.24)
  message(FATAL_ERROR "[vcpkg-bootstrap] CMake 3.24 or newer is required (found ${CMAKE_VERSION}).")
endif()
cmake_policy(VERSION 3.24)

set(_VCPKG_BOOTSTRAP_REPO_URL "https://github.com/microsoft/vcpkg.git")

option(VCPKG_BOOTSTRAP_ISOLATED "Keep vcpkg in the build directory (ignores ENV{VCPKG_ROOT})" OFF)
option(VCPKG_BOOTSTRAP_DISABLE "Disable vcpkg-bootstrap completely" OFF)
mark_as_advanced(VCPKG_BOOTSTRAP_DISABLE)


#######################################################################################
## Public API                                                                        ##
## Defined before anything can return early, so calls never become "Unknown command" ##
#######################################################################################

function(vcpkg_bootstrap_install)
  if(ARGC EQUAL 0)
    message(WARNING "[vcpkg-bootstrap] vcpkg_bootstrap_install() called without any port.")
    return()
  endif()
  string(REPLACE ";" " " _ports "${ARGN}")

  get_property(_active GLOBAL PROPERTY VCPKG_BOOTSTRAP_ACTIVE)
  if(NOT _active)
    message(WARNING
      "[vcpkg-bootstrap] vcpkg is not set up for this build, so vcpkg_bootstrap_install(${_ports}) "
      "does nothing. vcpkg-bootstrap has to run before the first project() call of the top-level project.")
    return()
  endif()

  if(NOT VCPKG_TOOLCHAIN OR NOT VCPKG_TARGET_TRIPLET)
    message(FATAL_ERROR
      "[vcpkg-bootstrap] vcpkg_bootstrap_install(${_ports}) must be called after project(): "
      "the vcpkg target triplet is only known once vcpkg's toolchain has run.")
  endif()

  if(VCPKG_MANIFEST_MODE)
    _vcpkg_bootstrap_warn_unlisted(${ARGN})
    return()
  endif()

  _vcpkg_bootstrap_run_install(FATAL ${ARGN})
endfunction()


#######################################################################################
## Helpers: git                                                                      ##
#######################################################################################

# Runs git. Without RESULT, a failing command is a fatal error that shows git's output.
function(_vcpkg_bootstrap_git)
  cmake_parse_arguments(PARSE_ARGV 0 _arg "" "WORKING_DIRECTORY;OUTPUT;RESULT" "")
  execute_process(
    COMMAND "${GIT_EXECUTABLE}" ${_arg_UNPARSED_ARGUMENTS}
    WORKING_DIRECTORY "${_arg_WORKING_DIRECTORY}"
    OUTPUT_VARIABLE _out
    ERROR_VARIABLE _out
    RESULT_VARIABLE _res
    OUTPUT_STRIP_TRAILING_WHITESPACE)
  if(NOT DEFINED _arg_RESULT AND NOT _res EQUAL 0)
    string(REPLACE ";" " " _cmd "${_arg_UNPARSED_ARGUMENTS}")
    message(FATAL_ERROR "[vcpkg-bootstrap] 'git ${_cmd}' in ${_arg_WORKING_DIRECTORY} failed:\n${_out}")
  endif()
  if(DEFINED _arg_OUTPUT)
    set(${_arg_OUTPUT} "${_out}" PARENT_SCOPE)
  endif()
  if(DEFINED _arg_RESULT)
    set(${_arg_RESULT} "${_res}" PARENT_SCOPE)
  endif()
endfunction()

# Sets <out> to TRUE if <ref> resolves to a commit in the checkout at <root>.
function(_vcpkg_bootstrap_has_commit root ref out)
  _vcpkg_bootstrap_git(cat-file -e "${ref}^{commit}" WORKING_DIRECTORY "${root}" RESULT _res)
  if(_res EQUAL 0)
    set(${out} TRUE PARENT_SCOPE)
  else()
    set(${out} FALSE PARENT_SCOPE)
  endif()
endfunction()

# Sets <out> to TRUE if HEAD of the checkout at <root> contains commit <ref>. vcpkg reads the
# versions database from the working tree, so HEAD must not be older than the baseline.
function(_vcpkg_bootstrap_head_contains root ref out)
  _vcpkg_bootstrap_git(merge-base --is-ancestor "${ref}" HEAD WORKING_DIRECTORY "${root}" RESULT _res)
  if(_res EQUAL 0)
    set(${out} TRUE PARENT_SCOPE)
  else()
    set(${out} FALSE PARENT_SCOPE)
  endif()
endfunction()


#######################################################################################
## Helpers: manifest                                                                 ##
#######################################################################################

# Sets <out> to the consumer's vcpkg.json path, or empty if there is none.
function(_vcpkg_bootstrap_manifest_file out)
  if(VCPKG_MANIFEST_DIR)
    set(_file "${VCPKG_MANIFEST_DIR}/vcpkg.json")
  else()
    set(_file "${CMAKE_SOURCE_DIR}/vcpkg.json")
  endif()
  if(EXISTS "${_file}")
    set(${out} "${_file}" PARENT_SCOPE)
  else()
    set(${out} "" PARENT_SCOPE)
  endif()
endfunction()

# Reads "builtin-baseline" from the consumer's manifest; empty if there is none.
function(_vcpkg_bootstrap_read_baseline out)
  set(${out} "" PARENT_SCOPE)
  _vcpkg_bootstrap_manifest_file(_file)
  if(NOT _file)
    return()
  endif()
  file(READ "${_file}" _json)
  string(JSON _baseline ERROR_VARIABLE _err GET "${_json}" "builtin-baseline")
  if(NOT _err)
    set(${out} "${_baseline}" PARENT_SCOPE)
  endif()
endfunction()

# Warns for ports passed to vcpkg_bootstrap_install() that are not listed in vcpkg.json.
function(_vcpkg_bootstrap_warn_unlisted)
  _vcpkg_bootstrap_manifest_file(_file)
  set(_listed "")
  if(_file)
    file(READ "${_file}" _json)
    string(JSON _count ERROR_VARIABLE _err LENGTH "${_json}" "dependencies")
    if(NOT _err AND _count GREATER 0)
      math(EXPR _last "${_count} - 1")
      foreach(_i RANGE ${_last})
        string(JSON _type TYPE "${_json}" "dependencies" ${_i})
        if(_type STREQUAL "STRING")
          string(JSON _name GET "${_json}" "dependencies" ${_i})
        else()
          string(JSON _name ERROR_VARIABLE _name_err GET "${_json}" "dependencies" ${_i} "name")
        endif()
        list(APPEND _listed "${_name}")
      endforeach()
    endif()
  endif()

  foreach(_port IN LISTS ARGN)
    string(REGEX REPLACE "[:[].*$" "" _base "${_port}")   # fmt[core]:x64-linux -> fmt
    if(NOT _base IN_LIST _listed)
      message(WARNING
        "[vcpkg-bootstrap] This project uses a vcpkg.json manifest, so vcpkg_bootstrap_install(${_port}) "
        "does nothing, and '${_base}' is not listed in the manifest's \"dependencies\". Add it there.")
    endif()
  endforeach()
endfunction()


#######################################################################################
## Helpers: vcpkg checkouts                                                          ##
#######################################################################################

# Existing, user-owned vcpkg: only check, never modify.
function(_vcpkg_bootstrap_check_external root)
  if(NOT EXISTS "${root}/scripts/buildsystems/vcpkg.cmake")
    message(FATAL_ERROR "[vcpkg-bootstrap] '${root}' does not look like a vcpkg root "
                        "(scripts/buildsystems/vcpkg.cmake is missing).")
  endif()
  _vcpkg_bootstrap_read_baseline(_baseline)
  if(NOT _baseline OR NOT EXISTS "${root}/.git" OR NOT GIT_EXECUTABLE)
    return()
  endif()
  _vcpkg_bootstrap_head_contains("${root}" "${_baseline}" _ok)
  if(NOT _ok)
    message(WARNING
      "[vcpkg-bootstrap] The vcpkg checkout in ${root} is older than builtin-baseline "
      "${_baseline}, so vcpkg will likely fail to resolve versions. vcpkg-bootstrap does "
      "not modify vcpkg installations it did not create; update it with "
      "'git -C \"${root}\" pull' (then run its bootstrap script).")
  endif()
endfunction()

# Script-owned vcpkg: clone, fetch, check out and bootstrap as needed.
# <exact>: TRUE if the checkout belongs to this build directory alone (isolated mode), so it may
# be moved to exactly the builtin-baseline in either direction.
function(_vcpkg_bootstrap_ensure_managed root exact)
  if(NOT GIT_EXECUTABLE)
    message(FATAL_ERROR "[vcpkg-bootstrap] git is required to clone vcpkg but was not found.")
  endif()

  cmake_path(GET root PARENT_PATH _parent)
  file(MAKE_DIRECTORY "${_parent}")

  # Serialize parallel configures (Debug + Release, IDE + terminal) sharing this checkout.
  message(CHECK_START "[vcpkg-bootstrap] Locking ${_parent}")
  file(LOCK "${_parent}/vcpkg-bootstrap.lock" GUARD FUNCTION TIMEOUT 1800 RESULT_VARIABLE _lock)
  if(_lock)
    message(CHECK_FAIL "failed")
    message(FATAL_ERROR "[vcpkg-bootstrap] Could not lock ${_parent}: ${_lock}")
  endif()
  message(CHECK_PASS "done")

  set(_need_bootstrap FALSE)
  set(_cloned FALSE)

  if(NOT EXISTS "${root}")
    # Full clone (no --depth): manifest versioning needs the registry history.
    # Clone into a temporary directory first so an interrupted clone never looks valid.
    set(_tmp "${root}.partial")
    file(REMOVE_RECURSE "${_tmp}")
    set(_clone_opts --quiet)
    if(CMAKE_HOST_WIN32)
      # vcpkg contains paths that exceed MAX_PATH below deep install directories.
      list(APPEND _clone_opts -c core.longpaths=true)
    endif()
    message(CHECK_START "[vcpkg-bootstrap] Cloning ${_VCPKG_BOOTSTRAP_REPO_URL} into ${root}")
    _vcpkg_bootstrap_git(clone ${_clone_opts} "${_VCPKG_BOOTSTRAP_REPO_URL}" "${_tmp}"
      WORKING_DIRECTORY "${_parent}" OUTPUT _out RESULT _res)
    if(NOT _res EQUAL 0)
      message(CHECK_FAIL "failed")
      file(REMOVE_RECURSE "${_tmp}")
      message(FATAL_ERROR "[vcpkg-bootstrap] git clone failed:\n${_out}")
    endif()
    file(RENAME "${_tmp}" "${root}")
    message(CHECK_PASS "done")
    set(_need_bootstrap TRUE)
    set(_cloned TRUE)
  elseif(NOT EXISTS "${root}/.vcpkg-root" OR NOT EXISTS "${root}/.git")
    message(FATAL_ERROR
      "[vcpkg-bootstrap] '${root}' exists but is not a vcpkg git checkout. "
      "Delete it to let vcpkg-bootstrap clone vcpkg again.")
  endif()

  set(_wanted "")
  _vcpkg_bootstrap_read_baseline(_baseline)
  if(VCPKG_BOOTSTRAP_REF)
    list(APPEND _wanted "${VCPKG_BOOTSTRAP_REF}")
  endif()
  if(_baseline)
    list(APPEND _wanted "${_baseline}")
  endif()

  # Only go to the network when something we need is missing locally.
  foreach(_ref IN LISTS _wanted)
    _vcpkg_bootstrap_has_commit("${root}" "${_ref}" _has)
    if(NOT _has)
      message(CHECK_START "[vcpkg-bootstrap] Fetching vcpkg (need ${_ref})")
      _vcpkg_bootstrap_git(fetch --quiet --tags origin WORKING_DIRECTORY "${root}" OUTPUT _out RESULT _res)
      if(NOT _res EQUAL 0)
        message(CHECK_FAIL "failed")
        message(FATAL_ERROR "[vcpkg-bootstrap] git fetch failed:\n${_out}")
      endif()
      message(CHECK_PASS "done")
      break()
    endif()
  endforeach()
  foreach(_ref IN LISTS _wanted)
    _vcpkg_bootstrap_has_commit("${root}" "${_ref}" _has)
    if(NOT _has)
      message(FATAL_ERROR "[vcpkg-bootstrap] '${_ref}' does not exist in ${_VCPKG_BOOTSTRAP_REPO_URL}.")
    endif()
  endforeach()

  if(VCPKG_BOOTSTRAP_REF)
    _vcpkg_bootstrap_git(rev-parse HEAD WORKING_DIRECTORY "${root}" OUTPUT _head)
    _vcpkg_bootstrap_git(rev-parse "${VCPKG_BOOTSTRAP_REF}^{commit}" WORKING_DIRECTORY "${root}" OUTPUT _target)
    if(NOT _head STREQUAL _target)
      message(STATUS "[vcpkg-bootstrap] Checking out ${VCPKG_BOOTSTRAP_REF} (${_target})")
      _vcpkg_bootstrap_git(-c advice.detachedHead=false checkout --detach "${_target}"
        WORKING_DIRECTORY "${root}")
      set(_need_bootstrap TRUE)
    endif()
  endif()

  if(_baseline AND VCPKG_BOOTSTRAP_REF)
    _vcpkg_bootstrap_head_contains("${root}" "${_baseline}" _ok)
    if(NOT _ok)
      message(WARNING
        "[vcpkg-bootstrap] VCPKG_BOOTSTRAP_REF ${VCPKG_BOOTSTRAP_REF} is older than builtin-baseline "
        "${_baseline}, so vcpkg will likely fail to resolve versions.")
    endif()
  elseif(_baseline AND (_cloned OR exact))
    # Exactly the baseline: vcpkg's own scripts and tool versions are part of the ABI hashes of
    # every package, so a checkout on another commit misses the binary cache and rebuilds
    # packages (Qt, Boost, ...) that were already built with this baseline. A fresh clone is
    # not used by anyone yet, an isolated one belongs to this build directory alone.
    _vcpkg_bootstrap_git(rev-parse HEAD WORKING_DIRECTORY "${root}" OUTPUT _head)
    _vcpkg_bootstrap_git(rev-parse "${_baseline}^{commit}" WORKING_DIRECTORY "${root}" OUTPUT _target)
    if(NOT _head STREQUAL _target)
      message(STATUS "[vcpkg-bootstrap] Checking out builtin-baseline ${_baseline}")
      _vcpkg_bootstrap_git(-c advice.detachedHead=false checkout --detach "${_target}"
        WORKING_DIRECTORY "${root}")
      set(_need_bootstrap TRUE)
    endif()
  elseif(_baseline)
    # The shared clone serves other projects with other baselines, possibly while they run
    # vcpkg: it only ever moves forward. An older baseline is already contained in HEAD.
    _vcpkg_bootstrap_head_contains("${root}" "${_baseline}" _ok)
    if(NOT _ok)
      message(STATUS "[vcpkg-bootstrap] Updating vcpkg to builtin-baseline ${_baseline}")
      _vcpkg_bootstrap_git(-c advice.detachedHead=false checkout --detach "${_baseline}"
        WORKING_DIRECTORY "${root}")
      set(_need_bootstrap TRUE)
    endif()
  endif()

  if(CMAKE_HOST_WIN32)
    set(_exe "${root}/vcpkg.exe")
    set(_bootstrap_script "${root}/bootstrap-vcpkg.bat")
  else()
    set(_exe "${root}/vcpkg")
    set(_bootstrap_script "${root}/bootstrap-vcpkg.sh")
  endif()
  if(NOT EXISTS "${_exe}")
    set(_need_bootstrap TRUE)
  endif()

  if(_need_bootstrap)
    message(CHECK_START "[vcpkg-bootstrap] Bootstrapping vcpkg")
    if(CMAKE_HOST_WIN32)
      set(_cmd cmd /c "${_bootstrap_script}")
    else()
      set(_cmd sh "${_bootstrap_script}")
    endif()
    execute_process(
      COMMAND ${_cmd} -disableMetrics
      WORKING_DIRECTORY "${root}"
      OUTPUT_VARIABLE _out
      ERROR_VARIABLE _out
      RESULT_VARIABLE _res)
    if(NOT _res EQUAL 0 OR NOT EXISTS "${_exe}")
      message(CHECK_FAIL "failed")
      message(FATAL_ERROR "[vcpkg-bootstrap] ${_bootstrap_script} failed (${_res}):\n${_out}")
    endif()
    message(CHECK_PASS "done")
  endif()
endfunction()

function(_vcpkg_bootstrap_default_install_dir out)
  if(CMAKE_HOST_WIN32)
    set(_base "$ENV{LOCALAPPDATA}")
  elseif(NOT "$ENV{XDG_CACHE_HOME}" STREQUAL "")
    set(_base "$ENV{XDG_CACHE_HOME}")
  elseif(NOT "$ENV{HOME}" STREQUAL "")
    set(_base "$ENV{HOME}/.cache")
  endif()
  if(NOT _base)
    message(FATAL_ERROR "[vcpkg-bootstrap] Cannot determine a per-user cache directory; "
                        "set VCPKG_BOOTSTRAP_INSTALL_DIR, VCPKG_ROOT or VCPKG_BOOTSTRAP_ISOLATED.")
  endif()
  file(TO_CMAKE_PATH "${_base}/vcpkg-bootstrap" _dir)
  set(${out} "${_dir}" PARENT_SCOPE)
endfunction()


#######################################################################################
## Helpers: Windows path lengths                                                     ##
#######################################################################################

# vcpkg's platform expressions ("platform" of dependencies and features): the identifiers that
# are true for the target triplet, from the variables its triplet file sets (vcpkg's definitions,
# see vcpkg.json's reference). Before project() VCPKG_TARGET_TRIPLET is usually not set yet; then
# it is vcpkg's default for Windows hosts: <architecture of the generator platform or the
# host>-windows. <out> is UNKNOWN if the triplet file is not found.
set(_VCPKG_BOOTSTRAP_PLATFORM_IDENTIFIERS
  x64 x86 arm arm32 arm64 arm64ec wasm32 mips64 windows mingw uwp xbox linux android ohos apple osx
  ios tvos watchos visionos bsd freebsd openbsd netbsd solaris emscripten qnx vxworks static
  staticcrt native)

function(_vcpkg_bootstrap_platform_identifiers root out)
  set(_arch "$ENV{PROCESSOR_ARCHITECTURE}")
  string(TOLOWER "${_arch}" _host_arch)
  if(CMAKE_GENERATOR_PLATFORM)
    string(TOLOWER "${CMAKE_GENERATOR_PLATFORM}" _arch)
  else()
    set(_arch "${_host_arch}")
  endif()
  foreach(_var _arch _host_arch)
    if(${_var} STREQUAL "amd64")
      set(${_var} x64)
    elseif(${_var} STREQUAL "win32")
      set(${_var} x86)
    endif()
  endforeach()
  set(_triplet "${_arch}-windows")
  set(_host "${_host_arch}-windows")
  if(VCPKG_TARGET_TRIPLET)
    set(_triplet "${VCPKG_TARGET_TRIPLET}")
  endif()
  if(VCPKG_HOST_TRIPLET)
    set(_host "${VCPKG_HOST_TRIPLET}")
  endif()

  set(_file "")
  set(_dirs ${VCPKG_OVERLAY_TRIPLETS})
  if(NOT "$ENV{VCPKG_OVERLAY_TRIPLETS}" STREQUAL "")
    list(APPEND _dirs $ENV{VCPKG_OVERLAY_TRIPLETS})
  endif()
  list(APPEND _dirs "${root}/triplets" "${root}/triplets/community")
  foreach(_dir IN LISTS _dirs)
    file(TO_CMAKE_PATH "${_dir}" _dir)
    cmake_path(ABSOLUTE_PATH _dir BASE_DIRECTORY "${CMAKE_SOURCE_DIR}" NORMALIZE)
    if(EXISTS "${_dir}/${_triplet}.cmake")
      set(_file "${_dir}/${_triplet}.cmake")
      break()
    endif()
  endforeach()
  if(NOT _file)
    set(${out} UNKNOWN PARENT_SCOPE)
    return()
  endif()

  # A triplet file only sets variables; read here, they stay in this function's scope.
  foreach(_var VCPKG_TARGET_ARCHITECTURE VCPKG_CMAKE_SYSTEM_NAME VCPKG_LIBRARY_LINKAGE
          VCPKG_CRT_LINKAGE VCPKG_XBOX_CONSOLE_TARGET)
    unset(${_var})
  endforeach()
  set(TARGET_TRIPLET "${_triplet}")
  set(PORT "")
  include("${_file}")

  set(_true "")
  set(_a "${VCPKG_TARGET_ARCHITECTURE}")
  set(_s "${VCPKG_CMAKE_SYSTEM_NAME}")
  foreach(_id x64 x86 arm64 arm64ec wasm32 mips64)
    if(_a STREQUAL _id)
      list(APPEND _true ${_id})
    endif()
  endforeach()
  if(_a STREQUAL "arm")
    list(APPEND _true arm arm32)
  elseif(_a STREQUAL "arm64")
    list(APPEND _true arm)
  endif()
  if(_s STREQUAL "" OR _s STREQUAL "WindowsStore" OR _s STREQUAL "MinGW")
    list(APPEND _true windows)
  endif()
  if(_s STREQUAL "" AND NOT "${VCPKG_XBOX_CONSOLE_TARGET}" STREQUAL "")
    list(APPEND _true xbox)
  endif()
  set(_systems
    mingw MinGW uwp WindowsStore linux Linux android Android ohos OHOS osx Darwin ios iOS
    tvos tvOS watchos watchOS visionos visionOS freebsd FreeBSD openbsd OpenBSD netbsd NetBSD
    solaris SunOS emscripten Emscripten qnx QNX vxworks VxWorks)
  while(_systems)
    list(POP_FRONT _systems _id _name)
    if(_s STREQUAL _name)
      list(APPEND _true ${_id})
    endif()
  endwhile()
  if(_s MATCHES "^(Darwin|iOS|tvOS|watchOS|visionOS)$")
    list(APPEND _true apple)
  endif()
  if(_s MATCHES "^(FreeBSD|OpenBSD|NetBSD)$")
    list(APPEND _true bsd)
  endif()
  if(VCPKG_LIBRARY_LINKAGE STREQUAL "static")
    list(APPEND _true static)
  endif()
  if(VCPKG_CRT_LINKAGE STREQUAL "static")
    list(APPEND _true staticcrt)
  endif()
  if(_triplet STREQUAL _host)
    list(APPEND _true native)
  endif()
  set(${out} "${_true}" PARENT_SCOPE)
endfunction()

# <out>: TRUE if the platform expression <expr> holds for the identifiers in <identifiers> (the
# true ones, from _vcpkg_bootstrap_platform_identifiers()). Also TRUE if it cannot be evaluated
# (identifiers UNKNOWN, an unknown identifier, a syntax this function does not know): such a
# dependency is checked, which is what happened before platform expressions were evaluated.
function(_vcpkg_bootstrap_platform_matches expr identifiers out)
  set(${out} TRUE PARENT_SCOPE)
  if(identifiers STREQUAL "UNKNOWN")
    return()
  endif()
  string(REGEX REPLACE "[A-Za-z0-9_]+|[!&|,()]|[ \t]" "" _rest "${expr}")
  if(NOT _rest STREQUAL "")
    return()
  endif()
  string(REGEX MATCHALL "[A-Za-z0-9_]+|[!&|,()]" _tokens "${expr}")
  set(_condition "")
  foreach(_token IN LISTS _tokens)
    if(_token MATCHES "^[()]$")
      string(APPEND _condition " ${_token}")
    elseif(_token STREQUAL "!" OR _token STREQUAL "not")
      string(APPEND _condition " NOT")
    elseif(_token STREQUAL "&" OR _token STREQUAL "and")
      string(APPEND _condition " AND")
    elseif(_token STREQUAL "|" OR _token STREQUAL ",")
      string(APPEND _condition " OR")
    elseif(_token IN_LIST _VCPKG_BOOTSTRAP_PLATFORM_IDENTIFIERS)
      if(_token IN_LIST identifiers)
        string(APPEND _condition " 1")
      else()
        string(APPEND _condition " 0")
      endif()
    else()
      return()
    endif()
  endforeach()
  cmake_language(EVAL CODE "
    if(${_condition})
      set(_result TRUE)
    else()
      set(_result FALSE)
    endif()")
  set(${out} ${_result} PARENT_SCOPE)
endfunction()

# Appends to <list_var> the port names of the JSON array at <member>... in <json>; entries are
# names or objects with a "name" ("dependencies", "default-features"). Objects whose "platform"
# does not hold for _vcpkg_bootstrap_platform (set by the caller) are left out.
function(_vcpkg_bootstrap_json_names json list_var)
  set(_names "${${list_var}}")
  string(JSON _count ERROR_VARIABLE _err LENGTH "${json}" ${ARGN})
  if(NOT _err AND _count GREATER 0)
    math(EXPR _last "${_count} - 1")
    foreach(_i RANGE ${_last})
      string(JSON _type TYPE "${json}" ${ARGN} ${_i})
      if(_type STREQUAL "STRING")
        string(JSON _name GET "${json}" ${ARGN} ${_i})
      else()
        string(JSON _name ERROR_VARIABLE _name_err GET "${json}" ${ARGN} ${_i} "name")
        string(JSON _platform ERROR_VARIABLE _platform_err GET "${json}" ${ARGN} ${_i} "platform")
        if(NOT _platform_err AND DEFINED _vcpkg_bootstrap_platform)
          _vcpkg_bootstrap_platform_matches("${_platform}" "${_vcpkg_bootstrap_platform}" _matches)
          if(NOT _matches)
            continue()
          endif()
        endif()
      endif()
      if(_name)
        list(APPEND _names "${_name}")
      endif()
    endforeach()
  endif()
  set(${list_var} "${_names}" PARENT_SCOPE)
endfunction()

# Ports built with CMake keep their objects in <build>/CMakeFiles/<target>.dir/<source path>.obj,
# one of the longest paths of a build. CMake 4.2+ names these directories and objects by short
# hashes instead with CMAKE_INTERMEDIATE_DIR_STRATEGY=SHORT (<build>/.o/<hash>/<hash>.obj), which it
# also reads from the environment when it starts. vcpkg builds ports with its own CMake and clears
# their environment on Windows except for the variables named in VCPKG_KEEP_ENV_VARS. Setting both
# here, before vcpkg runs, reaches every port build of this configure (manifest and classic mode)
# without changing vcpkg, its triplets or the package ABI. This project's own build is not
# affected: CMake read its environment before this runs. The user's own setting wins.
function(_vcpkg_bootstrap_short_build_paths)
  if(NOT CMAKE_HOST_WIN32)
    return()
  endif()
  if(NOT DEFINED ENV{CMAKE_INTERMEDIATE_DIR_STRATEGY})
    set(ENV{CMAKE_INTERMEDIATE_DIR_STRATEGY} SHORT)
  endif()
  set(_keep "$ENV{VCPKG_KEEP_ENV_VARS}")
  if(NOT "CMAKE_INTERMEDIATE_DIR_STRATEGY" IN_LIST _keep)
    list(APPEND _keep CMAKE_INTERMEDIATE_DIR_STRATEGY)
    set(ENV{VCPKG_KEEP_ENV_VARS} "${_keep}")
  endif()
endfunction()

# Directory of <port> as vcpkg would pick it: the overlay ports first (VCPKG_OVERLAY_PORTS, each a
# port directory or a directory of ports; relative to the top-level source directory), then the
# ports tree of <root>. Empty if not found.
function(_vcpkg_bootstrap_port_dir root port out)
  foreach(_overlay IN LISTS VCPKG_OVERLAY_PORTS)
    file(TO_CMAKE_PATH "${_overlay}" _overlay)
    cmake_path(ABSOLUTE_PATH _overlay BASE_DIRECTORY "${CMAKE_SOURCE_DIR}" NORMALIZE)
    string(REGEX REPLACE "/$" "" _overlay "${_overlay}")
    if(EXISTS "${_overlay}/vcpkg.json")
      file(READ "${_overlay}/vcpkg.json" _json)
      string(JSON _name ERROR_VARIABLE _err GET "${_json}" "name")
      if(_name STREQUAL port)
        set(${out} "${_overlay}" PARENT_SCOPE)
        return()
      endif()
    elseif(EXISTS "${_overlay}/${port}/vcpkg.json")
      set(${out} "${_overlay}/${port}" PARENT_SCOPE)
      return()
    endif()
  endforeach()
  if(EXISTS "${root}/ports/${port}/vcpkg.json")
    set(${out} "${root}/ports/${port}" PARENT_SCOPE)
  else()
    set(${out} "" PARENT_SCOPE)
  endif()
endfunction()

# Some ports fail to build beyond Windows' 260 character path limit. vcpkg knows which (they
# call vcpkg_buildpath_length_warning(<max>) with the longest <buildtrees>/<port> they tolerate)
# but warns only from inside the port build, deep in its output, after downloading and
# extracting the sources. Do the same check before vcpkg runs, for the ports the manifest
# installs and that are not installed in this build directory yet.
function(_vcpkg_bootstrap_check_path_lengths root hint)
  if(NOT CMAKE_HOST_WIN32 OR NOT IS_DIRECTORY "${root}/ports")
    return()
  endif()
  if(DEFINED VCPKG_MANIFEST_MODE AND NOT VCPKG_MANIFEST_MODE)
    return()
  endif()
  _vcpkg_bootstrap_manifest_file(_manifest)
  if(NOT _manifest)
    return()
  endif()
  file(READ "${_manifest}" _json)

  # Dependencies (and features) that are not for the target triplet are left out.
  _vcpkg_bootstrap_platform_identifiers("${root}" _vcpkg_bootstrap_platform)

  # What the manifest asks for: its dependencies and those of the enabled features.
  set(_features ${VCPKG_MANIFEST_FEATURES})
  if(NOT VCPKG_MANIFEST_NO_DEFAULT_FEATURES)
    _vcpkg_bootstrap_json_names("${_json}" _features "default-features")
  endif()
  set(_queue "")
  _vcpkg_bootstrap_json_names("${_json}" _queue "dependencies")
  foreach(_feature IN LISTS _features)
    _vcpkg_bootstrap_json_names("${_json}" _queue "features" "${_feature}" "dependencies")
  endforeach()

  # Follow the ports' own dependencies and default features (an approximation of vcpkg's plan:
  # features requested by dependents are not evaluated).
  set(_ports "")
  while(_queue)
    list(POP_FRONT _queue _port)
    if(_port IN_LIST _ports)
      continue()
    endif()
    _vcpkg_bootstrap_port_dir("${root}" "${_port}" _port_dir)
    if(NOT _port_dir)
      continue()
    endif()
    list(APPEND _ports "${_port}")
    set(_port_dir_${_port} "${_port_dir}")
    file(READ "${_port_dir}/vcpkg.json" _port_json)
    _vcpkg_bootstrap_json_names("${_port_json}" _queue "dependencies")
    set(_port_features "")
    _vcpkg_bootstrap_json_names("${_port_json}" _port_features "default-features")
    foreach(_feature IN LISTS _port_features)
      _vcpkg_bootstrap_json_names("${_port_json}" _queue "features" "${_feature}" "dependencies")
    endforeach()
  endwhile()

  set(_buildtrees "${root}/buildtrees")
  foreach(_option IN LISTS VCPKG_INSTALL_OPTIONS)
    if(_option MATCHES "^--x-buildtrees-root=(.+)$")
      file(TO_CMAKE_PATH "${CMAKE_MATCH_1}" _buildtrees)
    endif()
  endforeach()
  if(VCPKG_INSTALLED_DIR)
    set(_installed "${VCPKG_INSTALLED_DIR}")
  else()
    set(_installed "${CMAKE_BINARY_DIR}/vcpkg_installed")
  endif()

  set(_too_long "")
  foreach(_port IN LISTS _ports)
    file(STRINGS "${_port_dir_${_port}}/portfile.cmake" _line LIMIT_COUNT 1
         REGEX "vcpkg_buildpath_length_warning\\([0-9]+\\)")
    if(NOT _line MATCHES "vcpkg_buildpath_length_warning\\(([0-9]+)\\)")
      continue()
    endif()
    set(_max "${CMAKE_MATCH_1}")
    string(LENGTH "${_buildtrees}/${_port}" _length)
    file(GLOB _installed_lists "${_installed}/vcpkg/info/${_port}_*.list")
    if(_length GREATER _max AND NOT _installed_lists)
      string(APPEND _too_long "\n  ${_port}: ${_buildtrees}/${_port} has ${_length} characters, at most ${_max} work")
    endif()
  endforeach()

  if(_too_long)
    message(WARNING
      "[vcpkg-bootstrap] These ports will likely fail to build from source on Windows, because "
      "their build directories exceed the 260 character path limit (vcpkg's own limits):"
      "${_too_long}\n"
      "This is a limitation of MSVC, not of vcpkg-bootstrap: MSVC's compiler (cl.exe) cannot open "
      "paths longer than 260 characters, not even with Windows' long path support enabled, "
      "because it does not declare itself long path aware "
      "(https://learn.microsoft.com/windows/win32/fileio/maximum-file-path-limitation). "
      "Packages vcpkg restores from its binary cache are not affected, so this only matters for "
      "packages built here for the first time.\n"
      "To build them:\n"
      "  - Keep vcpkg in a short directory, as vcpkg recommends for these ports "
      "(https://learn.microsoft.com/vcpkg/maintainers/functions/vcpkg_buildpath_length_warning): "
      "${hint}\n"
      "  - Or build with a compiler that supports long paths, such as clang-cl (Visual Studio "
      "component \"C++ Clang tools for Windows\"), with Windows' long path support enabled. Use it "
      "for the project and all its C++ dependencies: C++ libraries built with MSVC and clang-cl "
      "cannot always be mixed (Qt cannot).")
  endif()
endfunction()


#######################################################################################
## Helpers: installing ports                                                         ##
#######################################################################################

# Runs `vcpkg install <ports>` (classic mode) into the build's install root.
# <on_error>: FATAL fails the configure, WARNING reports and continues.
function(_vcpkg_bootstrap_run_install on_error)
  set(_root "${VCPKG_BOOTSTRAP_ROOT}")
  if(CMAKE_HOST_WIN32)
    set(_exe "${_root}/vcpkg.exe")
  else()
    set(_exe "${_root}/vcpkg")
  endif()
  if(NOT EXISTS "${_exe}")
    message(FATAL_ERROR
      "[vcpkg-bootstrap] The vcpkg executable is missing: ${_exe}. Run the bootstrap-vcpkg script "
      "in ${_root}, or let vcpkg-bootstrap manage its own vcpkg.")
  endif()

  # vcpkg's toolchain decides the install root; fall back to our default before it ran.
  if(_VCPKG_INSTALLED_DIR)
    set(_installed "${_VCPKG_INSTALLED_DIR}")
  elseif(VCPKG_INSTALLED_DIR)
    set(_installed "${VCPKG_INSTALLED_DIR}")
  else()
    set(_installed "${CMAKE_BINARY_DIR}/vcpkg_installed")
  endif()

  set(_cmd "${_exe}" install ${ARGN}
    "--vcpkg-root=${_root}"
    "--triplet=${VCPKG_TARGET_TRIPLET}"
    "--x-install-root=${_installed}")
  if(VCPKG_HOST_TRIPLET)
    list(APPEND _cmd "--host-triplet=${VCPKG_HOST_TRIPLET}")
  endif()
  foreach(_dir IN LISTS VCPKG_OVERLAY_PORTS)
    list(APPEND _cmd "--overlay-ports=${_dir}")
  endforeach()
  foreach(_dir IN LISTS VCPKG_OVERLAY_TRIPLETS)
    list(APPEND _cmd "--overlay-triplets=${_dir}")
  endforeach()
  list(APPEND _cmd ${VCPKG_INSTALL_OPTIONS})

  string(REPLACE ";" " " _ports "${ARGN}")
  message(CHECK_START "[vcpkg-bootstrap] Installing ${_ports} (${VCPKG_TARGET_TRIPLET})")
  # vcpkg serializes concurrent use of one vcpkg root itself (filesystem lock on .vcpkg-root).
  execute_process(
    COMMAND "${CMAKE_COMMAND}" -E env VCPKG_DISABLE_METRICS=1 ${_cmd}
    WORKING_DIRECTORY "${_root}"
    OUTPUT_VARIABLE _out
    ERROR_VARIABLE _out
    RESULT_VARIABLE _res)
  file(MAKE_DIRECTORY "${CMAKE_BINARY_DIR}/vcpkg-bootstrap")
  file(APPEND "${CMAKE_BINARY_DIR}/vcpkg-bootstrap/install.log"
       "==== vcpkg install ${_ports} (${_res})\n${_out}\n")
  if(NOT _res EQUAL 0)
    message(CHECK_FAIL "failed")
    if(on_error STREQUAL "FATAL")
      message(FATAL_ERROR "[vcpkg-bootstrap] 'vcpkg install ${_ports}' failed (${_res}):\n${_out}")
    endif()
    message(WARNING "[vcpkg-bootstrap] 'vcpkg install ${_ports}' failed (${_res}):\n${_out}")
    return()
  endif()
  message(CHECK_PASS "done")
endfunction()


#######################################################################################
## Helpers: find_package() fallback provider                                         ##
#######################################################################################

# Sets <out> to TRUE if vcpkg port <port> provides the CMake package <package>.
# Deliberately strict: a wrong guess could install large, unrelated ports.
function(_vcpkg_bootstrap_port_provides port package out)
  set(${out} FALSE PARENT_SCOPE)
  set(_dir "${VCPKG_BOOTSTRAP_ROOT}/ports/${port}")
  if(NOT EXISTS "${_dir}/portfile.cmake")
    return()
  endif()
  file(READ "${_dir}/portfile.cmake" _portfile)

  # Meta-ports (e.g. boost) install nothing themselves but can pull in huge dependency sets.
  # CMake helper ports (e.g. boost-cmake) only serve other ports' builds, even if their usage
  # text mentions a package.
  if(_portfile MATCHES "VCPKG_POLICY_(EMPTY_PACKAGE|CMAKE_HELPER_PORT)[ \t]+enabled")
    return()
  endif()

  string(REPLACE "+" "\\+" _re "${package}")
  string(REPLACE "." "\\." _re "${_re}")

  # vcpkg_cmake_config_fixup(PACKAGE_NAME <package> ...)
  if(_portfile MATCHES "PACKAGE_NAME[ \t\r\n]+\"?${_re}\"?[ \t\r\n)]")
    set(${out} TRUE PARENT_SCOPE)
    return()
  endif()

  # The port's usage text: find_package(<package> ...)
  if(EXISTS "${_dir}/usage")
    file(READ "${_dir}/usage" _usage)
    if(_usage MATCHES "find_package\\([ \t]*${_re}[ \t\r\n)]")
      set(${out} TRUE PARENT_SCOPE)
      return()
    endif()
  endif()

  # Without PACKAGE_NAME, vcpkg's config fixup installs the CMake package under the port name.
  if(port STREQUAL package
     AND NOT _portfile MATCHES "PACKAGE_NAME"
     AND _portfile MATCHES "vcpkg_cmake_config_fixup|vcpkg_fixup_cmake_targets")
    set(${out} TRUE PARENT_SCOPE)
  endif()
endfunction()

# Sets <out> to the vcpkg port that provides CMake package <package>, or empty.
function(_vcpkg_bootstrap_port_for package out)
  set(${out} "" PARENT_SCOPE)
  set(_root "${VCPKG_BOOTSTRAP_ROOT}")

  # 1. Obvious candidates: fmt -> fmt, nlohmann_json -> nlohmann-json, ZLIB -> zlib.
  string(TOLOWER "${package}" _lower)
  string(REPLACE "_" "-" _dashed "${_lower}")
  set(_candidates "${_lower}" "${_dashed}")
  list(REMOVE_DUPLICATES _candidates)
  foreach(_port IN LISTS _candidates)
    _vcpkg_bootstrap_port_provides("${_port}" "${package}" _ok)
    if(_ok)
      set(${out} "${_port}" PARENT_SCOPE)
      return()
    endif()
    # The package's own port is a meta-port (Boost -> boost): never substitute another port.
    if(EXISTS "${_root}/ports/${_port}/portfile.cmake")
      file(STRINGS "${_root}/ports/${_port}/portfile.cmake" _meta
           REGEX "VCPKG_POLICY_EMPTY_PACKAGE[ \t]+enabled" LIMIT_COUNT 1)
      if(_meta)
        return()
      endif()
    endif()
  endforeach()

  # 2. Search the ports tree for ports mentioning the package name, then verify each.
  set(_files "")
  if(GIT_EXECUTABLE AND EXISTS "${_root}/.git")
    execute_process(
      COMMAND "${GIT_EXECUTABLE}" grep -l -F -e "${package}" -- "ports/*/portfile.cmake" "ports/*/usage"
      WORKING_DIRECTORY "${_root}"
      OUTPUT_VARIABLE _files
      ERROR_QUIET
      OUTPUT_STRIP_TRAILING_WHITESPACE)
    string(REPLACE "\n" ";" _files "${_files}")
  else()
    file(GLOB _all RELATIVE "${_root}" "${_root}/ports/*/portfile.cmake" "${_root}/ports/*/usage")
    foreach(_file IN LISTS _all)
      file(STRINGS "${_root}/${_file}" _hit REGEX "${package}" LIMIT_COUNT 1)
      if(_hit)
        list(APPEND _files "${_file}")
      endif()
    endforeach()
  endif()

  set(_ports "")
  foreach(_file IN LISTS _files)
    if(_file MATCHES "^ports/([^/]+)/")
      list(APPEND _ports "${CMAKE_MATCH_1}")
    endif()
  endforeach()
  list(REMOVE_DUPLICATES _ports)
  list(REMOVE_ITEM _ports ${_candidates})
  foreach(_port IN LISTS _ports)
    _vcpkg_bootstrap_port_provides("${_port}" "${package}" _ok)
    if(_ok)
      set(${out} "${_port}" PARENT_SCOPE)
      return()
    endif()
  endforeach()
endfunction()

# Installs the port providing <package> if there is one. <mode>: REQUIRED, DEFAULT or PROBE.
function(_vcpkg_bootstrap_try_auto_install package mode)
  get_property(_tried GLOBAL PROPERTY "_VCPKG_BOOTSTRAP_TRIED_${package}")
  if(_tried)
    return()
  endif()
  set_property(GLOBAL PROPERTY "_VCPKG_BOOTSTRAP_TRIED_${package}" TRUE)

  get_property(_active GLOBAL PROPERTY VCPKG_BOOTSTRAP_ACTIVE)
  if(NOT _active OR NOT VCPKG_TOOLCHAIN OR NOT VCPKG_TARGET_TRIPLET)
    return()
  endif()

  if(mode STREQUAL "PROBE")
    message(VERBOSE
      "[vcpkg-bootstrap] '${package}' not found; not installing it from vcpkg because "
      "find_package() was called with QUIET and without REQUIRED.")
    return()
  endif()

  _vcpkg_bootstrap_port_for("${package}" _port)
  if(NOT _port)
    set(_level VERBOSE)
    if(mode STREQUAL "REQUIRED")
      set(_level STATUS)
    endif()
    message(${_level}
      "[vcpkg-bootstrap] No vcpkg port provides the CMake package '${package}'. If vcpkg has it "
      "under another name, call vcpkg_bootstrap_install(<port>) before find_package().")
    return()
  endif()

  message(STATUS "[vcpkg-bootstrap] '${package}' not found elsewhere; installing vcpkg port '${_port}'")
  if(mode STREQUAL "REQUIRED")
    _vcpkg_bootstrap_run_install(FATAL "${_port}")
  else()
    _vcpkg_bootstrap_run_install(WARNING "${_port}")
  endif()
endfunction()

# Dependency provider for find_package(). A macro, so a successful pre-check sets the result
# variables in the caller's scope exactly like find_package() would.
# vcpkg has the lowest priority: if the package is found anywhere else, that one is used.
# If <Package>_FOUND is not true after this provider, CMake continues with its built-in
# find_package() using the caller's original arguments. A value already there counts as
# well: one from an earlier find_package() of the same package (e.g. other components), or
# a cached one (pkg_check_modules() caches <prefix>_FOUND, and the prefix is often the
# package name). So it is set to FALSE first; a normal variable also hides a cached one.
macro(_vcpkg_bootstrap_provide _vb_method _vb_package)
  set(${_vb_package}_FOUND FALSE)
  set(_vb_args ${ARGN})
  get_property(_vb_busy GLOBAL PROPERTY _VCPKG_BOOTSTRAP_PROVIDER_BUSY)
  if(NOT _vb_busy AND NOT VCPKG_MANIFEST_MODE)
    set_property(GLOBAL PROPERTY _VCPKG_BOOTSTRAP_PROVIDER_BUSY TRUE)

    # Pre-check with the caller's version/components, so an outdated package elsewhere
    # does not count as found.
    set(_vb_check_args ${_vb_args})
    list(REMOVE_ITEM _vb_check_args REQUIRED)
    find_package(${_vb_package} ${_vb_check_args} QUIET BYPASS_PROVIDER)

    if(NOT ${_vb_package}_FOUND)
      unset(${_vb_package}_FOUND)
      string(TOUPPER "${_vb_package}" _vb_upper)
      unset(${_vb_upper}_FOUND)

      if("REQUIRED" IN_LIST _vb_args)
        set(_vb_mode REQUIRED)
      elseif("QUIET" IN_LIST _vb_args)
        set(_vb_mode PROBE)
      else()
        set(_vb_mode DEFAULT)
      endif()
      _vcpkg_bootstrap_try_auto_install("${_vb_package}" ${_vb_mode})
    endif()

    set_property(GLOBAL PROPERTY _VCPKG_BOOTSTRAP_PROVIDER_BUSY FALSE)
  endif()
  unset(_vb_args)
  unset(_vb_busy)
  unset(_vb_check_args)
  unset(_vb_upper)
  unset(_vb_mode)
endmacro()

# Writes the provider file and prepends it to CMAKE_PROJECT_TOP_LEVEL_INCLUDES, which the
# first project() call reads. Prepending means a provider listed by the user (e.g. cmake-conan)
# is registered later and therefore wins.
function(_vcpkg_bootstrap_register_provider)
  set(_file "${CMAKE_BINARY_DIR}/vcpkg-bootstrap/provider.cmake")
  set(_content [=[
# Generated by vcpkg-bootstrap. Registers the find_package() fallback that installs missing
# packages from vcpkg. Does nothing unless vcpkg-bootstrap ran in the current configure, so a
# stale entry in CMAKE_PROJECT_TOP_LEVEL_INCLUDES is harmless.
get_property(_vcpkg_bootstrap_active GLOBAL PROPERTY VCPKG_BOOTSTRAP_ACTIVE)
if(_vcpkg_bootstrap_active AND COMMAND _vcpkg_bootstrap_provide)
  cmake_language(SET_DEPENDENCY_PROVIDER _vcpkg_bootstrap_provide SUPPORTED_METHODS FIND_PACKAGE)
endif()
unset(_vcpkg_bootstrap_active)
]=])
  set(_old "")
  if(EXISTS "${_file}")
    file(READ "${_file}" _old)
  endif()
  if(NOT _old STREQUAL _content)
    file(WRITE "${_file}" "${_content}")
  endif()

  set(_includes ${CMAKE_PROJECT_TOP_LEVEL_INCLUDES})
  list(REMOVE_ITEM _includes "${_file}")

  foreach(_include IN LISTS _includes)
    set(_path "${_include}")
    if(NOT IS_ABSOLUTE "${_path}")
      if(EXISTS "${CMAKE_SOURCE_DIR}/${_path}")
        set(_path "${CMAKE_SOURCE_DIR}/${_path}")
      else()
        set(_path "${CMAKE_BINARY_DIR}/${_path}")
      endif()
    endif()
    if(EXISTS "${_path}" AND NOT IS_DIRECTORY "${_path}")
      file(READ "${_path}" _text)
      if(_text MATCHES "SET_DEPENDENCY_PROVIDER")
        message(STATUS
          "[vcpkg-bootstrap] Another dependency provider is configured (${_include}); it takes "
          "precedence, so find_package() will not install missing packages from vcpkg. "
          "vcpkg_bootstrap_install() still works.")
        break()
      endif()
    endif()
  endforeach()

  list(PREPEND _includes "${_file}")
  set(CMAKE_PROJECT_TOP_LEVEL_INCLUDES "${_includes}" CACHE STRING
      "Files included during the first project() call (vcpkg-bootstrap prepends its provider)" FORCE)
endfunction()


#######################################################################################
## Main                                                                              ##
#######################################################################################

# Isolated mode keeps everything vcpkg writes in the build directory. vcpkg itself writes outside
# of its root by default: its binary cache (%LOCALAPPDATA%/vcpkg/archives, ~/.cache/vcpkg/archives)
# and the cache of git registries (.../vcpkg/registries); user settings in the environment can send
# downloads and binary caches anywhere. vcpkg reads all of these from its environment, which the
# vcpkg runs of this configure (manifest and classic mode) inherit, so they are set here:
#   binary cache   <build>/vcpkg-bootstrap/archives (the only binary source)
#   registries     <build>/vcpkg-bootstrap/registries
#   downloads      <vcpkg root>/downloads (vcpkg's default)
# Like ENV{VCPKG_ROOT}, the user's own values are ignored, with a note.
function(_vcpkg_bootstrap_isolate_caches root)
  set(_dir "${CMAKE_BINARY_DIR}/vcpkg-bootstrap")
  file(MAKE_DIRECTORY "${_dir}/archives" "${_dir}/registries")
  file(TO_NATIVE_PATH "${_dir}/archives" _archives)
  file(TO_NATIVE_PATH "${_dir}/registries" _registries)

  set(_ignored "")
  foreach(_var VCPKG_BINARY_SOURCES VCPKG_DEFAULT_BINARY_CACHE X_VCPKG_REGISTRIES_CACHE VCPKG_DOWNLOADS)
    if(NOT "$ENV{${_var}}" STREQUAL "")
      list(APPEND _ignored "${_var}")
    endif()
  endforeach()
  if(_ignored)
    list(JOIN _ignored ", " _ignored)
    message(STATUS
      "[vcpkg-bootstrap] Isolated mode: ignoring ${_ignored} from the environment; vcpkg's caches "
      "and downloads stay in the build directory.")
  endif()

  set(ENV{VCPKG_DEFAULT_BINARY_CACHE} "${_archives}")
  set(ENV{VCPKG_BINARY_SOURCES} "clear;files,${_archives},readwrite")
  set(ENV{X_VCPKG_REGISTRIES_CACHE} "${_registries}")
  unset(ENV{VCPKG_DOWNLOADS})
endfunction()

function(_vcpkg_bootstrap_activate root)
  set_property(GLOBAL PROPERTY VCPKG_BOOTSTRAP_ACTIVE TRUE)
  set(VCPKG_BOOTSTRAP_ROOT "${root}" CACHE INTERNAL "vcpkg root used by vcpkg-bootstrap")
endfunction()

# CMake 4.5+ initializes CMAKE_TOOLCHAIN_FILE of try_compile projects (the compiler checks of
# project(), and those of vcpkg's detect_compiler and port builds, which inherit the environment)
# from ENV{CMAKE_TOOLCHAIN_FILE}. A value other than the toolchain in use makes them fail with
# "Failed to generate test project build system", so the variable is set to that toolchain.
function(_vcpkg_bootstrap_align_env_toolchain toolchain)
  if(NOT "$ENV{CMAKE_TOOLCHAIN_FILE}" STREQUAL "")
    set(ENV{CMAKE_TOOLCHAIN_FILE} "${toolchain}")
  endif()
endfunction()

function(_vcpkg_bootstrap_main)
  if(VCPKG_BOOTSTRAP_DISABLE)
    message(STATUS "[vcpkg-bootstrap] Disabled (VCPKG_BOOTSTRAP_DISABLE).")
    return()
  endif()

  _vcpkg_bootstrap_short_build_paths()
  find_package(Git QUIET)

  # --- Included after project(): the toolchain can no longer be changed ----------------
  if(DEFINED PROJECT_NAME)
    if(VCPKG_TOOLCHAIN)
      # vcpkg is already active (e.g. a parent project set it up): explicit installs still work.
      if(Z_VCPKG_ROOT_DIR)
        set(_root "${Z_VCPKG_ROOT_DIR}")
      else()
        string(REGEX REPLACE "/scripts/buildsystems/vcpkg\\.cmake$" "" _root "${CMAKE_TOOLCHAIN_FILE}")
      endif()
      _vcpkg_bootstrap_activate("${_root}")
      message(STATUS
        "[vcpkg-bootstrap] Included after project(${PROJECT_NAME}); vcpkg's toolchain is already "
        "active (${_root}), so vcpkg_bootstrap_install() is available.")
    else()
      message(WARNING
        "[vcpkg-bootstrap] Included after project(${PROJECT_NAME}); the toolchain can no longer be "
        "changed, so nothing is done. Include vcpkg-bootstrap before the first project() call.")
    endif()
    return()
  endif()

  # --- Toolchain requested by the user (CMake also reads it from the environment) ------
  if(DEFINED CMAKE_TOOLCHAIN_FILE)
    file(TO_CMAKE_PATH "${CMAKE_TOOLCHAIN_FILE}" _user_toolchain)
  elseif(NOT "$ENV{CMAKE_TOOLCHAIN_FILE}" STREQUAL "")
    file(TO_CMAKE_PATH "$ENV{CMAKE_TOOLCHAIN_FILE}" _user_toolchain)
  else()
    set(_user_toolchain "")
  endif()
  set(_own_toolchain "")
  if(DEFINED CACHE{_VCPKG_BOOTSTRAP_TOOLCHAIN_FILE})
    set(_own_toolchain "$CACHE{_VCPKG_BOOTSTRAP_TOOLCHAIN_FILE}")
  endif()
  if(_own_toolchain AND _user_toolchain STREQUAL _own_toolchain)
    set(_user_toolchain "")   # set by an earlier run of this script, not by the user
  endif()

  # A vcpkg toolchain given by the user (command line, preset, IDE integration) wins.
  if(_user_toolchain MATCHES "/scripts/buildsystems/vcpkg\\.cmake$")
    string(REGEX REPLACE "/scripts/buildsystems/vcpkg\\.cmake$" "" _root "${_user_toolchain}")
    message(STATUS "[vcpkg-bootstrap] Using the vcpkg toolchain given by the user: ${_user_toolchain}")
    _vcpkg_bootstrap_check_external("${_root}")
    _vcpkg_bootstrap_align_env_toolchain("${_user_toolchain}")
    _vcpkg_bootstrap_activate("${_root}")
    _vcpkg_bootstrap_register_provider()
    return()
  endif()

  # --- Where vcpkg comes from ----------------------------------------------------------
  # ENV{VCPKG_ROOT} is often set by an IDE (Visual Studio developer environment) to a bundled
  # vcpkg without a ports tree. That one works in manifest mode when the manifest has a
  # builtin-baseline (or a vcpkg-configuration.json defines the registry), but it cannot install
  # ports in classic mode (vcpkg_bootstrap_install(), find_package() fallback). Without such a
  # manifest it is skipped in favour of a managed vcpkg.
  set(_env_root "")
  set(_env_note "")
  if(NOT VCPKG_BOOTSTRAP_ROOT_DIR AND NOT VCPKG_BOOTSTRAP_ISOLATED AND NOT "$ENV{VCPKG_ROOT}" STREQUAL "")
    file(TO_CMAKE_PATH "$ENV{VCPKG_ROOT}" _env_root)
    if(NOT EXISTS "${_env_root}/scripts/buildsystems/vcpkg.cmake")
      # A leftover setting (the vcpkg was moved or deleted): not a reason to fail.
      message(STATUS
        "[vcpkg-bootstrap] Ignoring ENV{VCPKG_ROOT} (${_env_root}): not a vcpkg root (no "
        "scripts/buildsystems/vcpkg.cmake). Using a vcpkg managed by vcpkg-bootstrap instead.")
      set(_env_root "")
    elseif(EXISTS "${_env_root}/vcpkg-bundle.json" OR NOT IS_DIRECTORY "${_env_root}/ports")
      _vcpkg_bootstrap_manifest_file(_manifest)
      _vcpkg_bootstrap_read_baseline(_baseline)
      set(_registry_config FALSE)
      if(_manifest)
        cmake_path(GET _manifest PARENT_PATH _manifest_dir)
        if(EXISTS "${_manifest_dir}/vcpkg-configuration.json")
          set(_registry_config TRUE)
        endif()
      endif()
      set(_manifest_off FALSE)
      if(DEFINED VCPKG_MANIFEST_MODE AND NOT VCPKG_MANIFEST_MODE)
        set(_manifest_off TRUE)
      endif()

      if(_manifest AND NOT _manifest_off AND (_baseline OR _registry_config))
        # Printed below, once it is clear that this vcpkg is really used.
        set(_env_note
          "[vcpkg-bootstrap] ENV{VCPKG_ROOT} is a bundled vcpkg (e.g. Visual Studio's); using it "
          "because the manifest pins a baseline. (vcpkg_bootstrap_install() and the find_package() "
          "fallback are inactive in manifest mode anyway.)")
      else()
        if(NOT _manifest)
          set(_reason "no vcpkg.json found")
        elseif(_manifest_off)
          set(_reason "VCPKG_MANIFEST_MODE is OFF")
        else()
          set(_reason "vcpkg.json has no builtin-baseline")
        endif()
        message(STATUS
          "[vcpkg-bootstrap] Ignoring ENV{VCPKG_ROOT} (${_env_root}): ${_reason}. It is a bundled "
          "vcpkg without a ports tree (e.g. Visual Studio's), which only works with a vcpkg.json "
          "that has a builtin-baseline. Using a vcpkg managed by vcpkg-bootstrap instead.")
        set(_env_root "")
      endif()
    endif()
  endif()

  if(VCPKG_BOOTSTRAP_ROOT_DIR)
    file(TO_CMAKE_PATH "${VCPKG_BOOTSTRAP_ROOT_DIR}" _root)
    cmake_path(ABSOLUTE_PATH _root BASE_DIRECTORY "${CMAKE_SOURCE_DIR}" NORMALIZE)
    set(_managed FALSE)
    set(_source "VCPKG_BOOTSTRAP_ROOT_DIR")
  elseif(VCPKG_BOOTSTRAP_ISOLATED)
    set(_root "${CMAKE_BINARY_DIR}/vcpkg")
    set(_managed TRUE)
    set(_source "isolated")
  elseif(_env_root)
    set(_root "${_env_root}")
    set(_managed FALSE)
    set(_source "ENV{VCPKG_ROOT}")
  else()
    if(VCPKG_BOOTSTRAP_INSTALL_DIR)
      file(TO_CMAKE_PATH "${VCPKG_BOOTSTRAP_INSTALL_DIR}" _dir)
    else()
      _vcpkg_bootstrap_default_install_dir(_dir)
    endif()
    cmake_path(ABSOLUTE_PATH _dir BASE_DIRECTORY "${CMAKE_SOURCE_DIR}" NORMALIZE)
    set(_root "${_dir}/vcpkg")
    set(_managed TRUE)
    set(_source "shared")
  endif()
  cmake_path(SET _root NORMALIZE "${_root}")
  string(REGEX REPLACE "/$" "" _root "${_root}")
  set(_toolchain "${_root}/scripts/buildsystems/vcpkg.cmake")

  # Chosen by the environment (ENV{VCPKG_ROOT}, the per-user cache) rather than by a setting of
  # this build directory. Such a choice can differ between configures of the same build
  # directory just because they run in different shells: a Visual Studio developer prompt (and
  # IDEs that load it, e.g. VS Code's CMake Tools) sets ENV{VCPKG_ROOT} to the bundled vcpkg,
  # a plain terminal to the user's own one or not at all.
  set(_from_env FALSE)
  if(_source STREQUAL "ENV{VCPKG_ROOT}" OR (_source STREQUAL "shared" AND NOT VCPKG_BOOTSTRAP_INSTALL_DIR))
    set(_from_env TRUE)
  endif()

  # --- CMake only reads the toolchain on the first configure of a build directory ------
  # CMAKE_PLATFORM_INFO_INITIALIZED is cached by the first project() call. Set without our
  # toolchain means this build directory was configured before without vcpkg, and CMake would
  # silently ignore the toolchain set below.
  if(NOT _own_toolchain AND CMAKE_PLATFORM_INFO_INITIALIZED)
    message(FATAL_ERROR
      "[vcpkg-bootstrap] This build directory (${CMAKE_BINARY_DIR}) was configured before without "
      "vcpkg's toolchain. CMake only reads the toolchain file on the first configure of a build "
      "directory, so vcpkg cannot be set up here. Delete the build directory (or its CMakeCache.txt) "
      "and configure again.")
  endif()
  if(_own_toolchain)
    set(_before "${_own_toolchain}")
    set(_now "${_toolchain}")
    if(CMAKE_HOST_WIN32)
      string(TOLOWER "${_before}" _before)
      string(TOLOWER "${_now}" _now)
    endif()
    if(NOT _before STREQUAL _now)
      string(REGEX REPLACE "/scripts/buildsystems/vcpkg\\.cmake$" "" _before_root "${_own_toolchain}")
      # Was the configured vcpkg chosen by the environment too? Build directories configured by
      # an older version of this script do not record it: then everything but isolated mode was.
      if(DEFINED CACHE{_VCPKG_BOOTSTRAP_FROM_ENV})
        set(_before_from_env "$CACHE{_VCPKG_BOOTSTRAP_FROM_ENV}")
        set(_before_managed "$CACHE{_VCPKG_BOOTSTRAP_MANAGED}")
      else()
        _vcpkg_bootstrap_default_install_dir(_default_dir)
        set(_cmp_root "${_before_root}")
        set(_cmp_isolated "${CMAKE_BINARY_DIR}/vcpkg")
        set(_cmp_shared "${_default_dir}/vcpkg")
        if(CMAKE_HOST_WIN32)
          string(TOLOWER "${_cmp_root};${_cmp_isolated};${_cmp_shared}" _lower)
          list(GET _lower 0 _cmp_root)
          list(GET _lower 1 _cmp_isolated)
          list(GET _lower 2 _cmp_shared)
        endif()
        set(_before_from_env TRUE)
        set(_before_managed FALSE)
        if(_cmp_root STREQUAL _cmp_isolated)
          set(_before_from_env FALSE)
          set(_before_managed TRUE)
        elseif(_cmp_root STREQUAL _cmp_shared)
          set(_before_managed TRUE)
        endif()
      endif()

      if(_from_env AND _before_from_env AND EXISTS "${_own_toolchain}")
        # Only the environment differs, and the new location could not take effect anyway: keep
        # the vcpkg this build directory was configured with instead of failing.
        message(STATUS
          "[vcpkg-bootstrap] The environment points to another vcpkg (${_root}) than the one this "
          "build directory was configured with; keeping ${_before_root}, since CMake only reads "
          "the toolchain file on the first configure. Delete the build directory to switch.")
        set(_root "${_before_root}")
        set(_toolchain "${_own_toolchain}")
        set(_managed ${_before_managed})
        set(_source "configured before")
        set(_env_note "")
      else()
        message(FATAL_ERROR
          "[vcpkg-bootstrap] The vcpkg location changed since this build directory was configured:\n"
          "  before: ${_own_toolchain}\n"
          "  now:    ${_toolchain}\n"
          "CMake only reads the toolchain file on the first configure of a build directory, so the "
          "change cannot take effect. Delete the build directory (or its CMakeCache.txt) and configure again.")
      endif()
    endif()
  endif()

  if(_env_note)
    message(STATUS "${_env_note}")
  endif()

  message(STATUS "[vcpkg-bootstrap] Using vcpkg (${_source}): ${_root}")
  if(_source STREQUAL "isolated")
    _vcpkg_bootstrap_isolate_caches("${_root}")
  endif()
  if(_managed)
    set(_exact FALSE)
    if(_source STREQUAL "isolated")
      set(_exact TRUE)
    endif()
    _vcpkg_bootstrap_ensure_managed("${_root}" ${_exact})
  else()
    _vcpkg_bootstrap_check_external("${_root}")
  endif()

  if(_source STREQUAL "isolated")
    string(CONCAT _hint "in isolated mode vcpkg lives in the build directory, so turn isolated "
                        "mode off and choose a short directory: -DVCPKG_BOOTSTRAP_ISOLATED=OFF "
                        "-DVCPKG_BOOTSTRAP_INSTALL_DIR=<short directory>")
  elseif(_managed)
    set(_hint "-DVCPKG_BOOTSTRAP_INSTALL_DIR=<short directory>")
  else()
    set(_hint "move this vcpkg to a short directory, or use the subst command.")
  endif()
  _vcpkg_bootstrap_check_path_lengths("${_root}" "${_hint}")

  # --- Keep a user toolchain (cross-compiling, Conan, ...) by chainloading it ----------
  if(_user_toolchain)
    set(_chainload "${_user_toolchain}")
    # CMake resolves a relative toolchain path against the build dir, then the source dir.
    if(NOT IS_ABSOLUTE "${_chainload}")
      if(EXISTS "${CMAKE_BINARY_DIR}/${_chainload}")
        set(_chainload "${CMAKE_BINARY_DIR}/${_chainload}")
      else()
        set(_chainload "${CMAKE_SOURCE_DIR}/${_chainload}")
      endif()
    endif()
    set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${_chainload}" CACHE FILEPATH "Toolchain loaded by vcpkg's toolchain")
    message(STATUS "[vcpkg-bootstrap] Chainloading toolchain: ${VCPKG_CHAINLOAD_TOOLCHAIN_FILE}")
  endif()

  # Install locations are vcpkg's defaults: manifest mode -> ${CMAKE_BINARY_DIR}/vcpkg_installed,
  # classic mode -> <vcpkg root>/installed (inside the build directory in isolated mode).
  set(_VCPKG_BOOTSTRAP_TOOLCHAIN_FILE "${_toolchain}" CACHE INTERNAL "")
  set(_VCPKG_BOOTSTRAP_FROM_ENV ${_from_env} CACHE INTERNAL "")
  set(_VCPKG_BOOTSTRAP_MANAGED ${_managed} CACHE INTERNAL "")
  set(CMAKE_TOOLCHAIN_FILE "${_toolchain}" CACHE FILEPATH "vcpkg toolchain (set by vcpkg-bootstrap)" FORCE)
  _vcpkg_bootstrap_align_env_toolchain("${_toolchain}")

  _vcpkg_bootstrap_activate("${_root}")
  _vcpkg_bootstrap_register_provider()
endfunction()

_vcpkg_bootstrap_main()