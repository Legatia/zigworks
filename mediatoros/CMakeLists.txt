cmake_minimum_required(VERSION 3.16)
project(mediatoros VERSION 0.1.0 LANGUAGES C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS OFF)

if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  set(CMAKE_BUILD_TYPE Release)
endif()

option(MEDIATOROS_NATIVE "Tune the build for this CPU (-march=native)" OFF)
option(MEDIATOROS_WERROR "Treat warnings as errors" OFF)
option(MEDIATOROS_SANITIZE "Build with AddressSanitizer and UndefinedBehaviorSanitizer" OFF)

add_library(mediatoroscore STATIC
  src/json.c
  src/caps.c
  src/threads.c
  src/bench.c
  src/probe.c
  src/accel_windows.c
  src/accel_vulkan.c
  src/accel_linux.c
  src/accel_macos.c
  src/plan.c
  src/cost.c
  src/sched.c
  src/exec.c
  src/backend_ref.c
  src/backend_llama.c
  src/files.c
  src/tools.c
  src/approve.c
  src/sandbox.c
  src/rpc.c
  src/giveway.c
  src/tune.c
  src/pairs.c
  src/gguf.c
  src/tkernel.c
  src/train.c
  src/sort.c
  src/pictures.c
  src/voice.c
  src/pick.c
  src/pth.c
  src/safetensors.c
  src/wan.c
  src/wanlearn.c
  src/sound.c
  src/dac.c)
target_include_directories(mediatoroscore PUBLIC include)

if(MSVC)
  target_compile_options(mediatoroscore PUBLIC /W3)
else()
  target_compile_options(mediatoroscore PUBLIC -Wall -Wextra -Wpedantic -Wshadow -Wstrict-prototypes)
  if(MEDIATOROS_WERROR)
    target_compile_options(mediatoroscore PUBLIC -Werror)
  endif()
  if(MEDIATOROS_NATIVE)
    target_compile_options(mediatoroscore PUBLIC -march=native)
  endif()
  if(MEDIATOROS_SANITIZE)
    target_compile_options(mediatoroscore PUBLIC -fsanitize=address,undefined -fno-omit-frame-pointer -g)
    target_link_options(mediatoroscore PUBLIC -fsanitize=address,undefined)
  endif()
endif()

find_package(Threads)
if(Threads_FOUND)
  target_link_libraries(mediatoroscore PUBLIC Threads::Threads)
endif()
if(NOT WIN32)
  target_link_libraries(mediatoroscore PUBLIC m ${CMAKE_DL_LIBS})
endif()

add_executable(mediatoros src/main.c)
target_link_libraries(mediatoros PRIVATE mediatoroscore)

enable_testing()
foreach(t json caps plan cost sched exec backend tools approve sandbox fuzz tune pairs giveway tkernel train sort voice pick pth sound dac safetensors wan)
  add_executable(test_${t} tests/test_${t}.c)
  target_link_libraries(test_${t} PRIVATE mediatoroscore)
  if(t STREQUAL "dac") # a tiny sound codec, and the same with one book alone, written by scripts/voice/make-test-codec.py
    add_test(NAME ${t} COMMAND test_${t} ${CMAKE_CURRENT_SOURCE_DIR}/tests/tiny_codec.pth ${CMAKE_CURRENT_SOURCE_DIR}/tests/tiny_codec1.pth
                                         ${CMAKE_CURRENT_SOURCE_DIR}/tests/far_codec.pth ${CMAKE_CURRENT_SOURCE_DIR}/tests/wide_codec.pth)
  elseif(t STREQUAL "pth")
    add_test(NAME ${t} COMMAND test_${t} ${CMAKE_CURRENT_SOURCE_DIR}/tests/tiny_codec.pth ${CMAKE_CURRENT_SOURCE_DIR}/tests/loop.pth)
  else()
    add_test(NAME ${t} COMMAND test_${t})
  endif()
endforeach()
# the llama.cpp backend, against stand-ins for the library
foreach(v "" _older _missing _train)
  add_library(fake_llama${v} MODULE tests/fake_llama.c)
endforeach()
target_compile_definitions(fake_llama_older PRIVATE FAKE_OLDER)
target_compile_definitions(fake_llama_missing PRIVATE FAKE_MISSING)
target_compile_definitions(fake_llama_train PRIVATE FAKE_TRAIN)
add_executable(make_model tests/make_model.c) # a tiny model for the checks of the command
add_executable(wan_time tests/wan_time.c) # times a step of training a video model; the test tries it on a small one
target_link_libraries(wan_time PRIVATE mediatoroscore)
add_test(NAME wan-time COMMAND wan_time try wan-time-small.safetensors)
add_executable(test_llama tests/test_llama.c)
target_link_libraries(test_llama PRIVATE mediatoroscore)
add_executable(test_pictures tests/test_pictures.c)
target_link_libraries(test_pictures PRIVATE mediatoroscore)
add_test(NAME pictures COMMAND test_pictures $<TARGET_FILE:fake_llama>)
add_test(NAME run COMMAND ${CMAKE_COMMAND} -DMEDIATOROS=$<TARGET_FILE:mediatoros> -P ${CMAKE_CURRENT_SOURCE_DIR}/tests/run.cmake)
add_test(NAME llama COMMAND test_llama $<TARGET_FILE:fake_llama> $<TARGET_FILE:fake_llama_older>
         $<TARGET_FILE:fake_llama_missing> $<TARGET_FILE:fake_llama_train>)
add_test(NAME finetune
  COMMAND ${CMAKE_COMMAND} -DMEDIATOROS=$<TARGET_FILE:mediatoros> -DPLAIN=$<TARGET_FILE:fake_llama> -DTRAIN=$<TARGET_FILE:fake_llama_train>
          -DTINY=$<TARGET_FILE:make_model> -P ${CMAKE_CURRENT_SOURCE_DIR}/tests/finetune.cmake)
add_test(NAME voice-command
  COMMAND ${CMAKE_COMMAND} -DMEDIATOROS=$<TARGET_FILE:mediatoros> -DPLAIN=$<TARGET_FILE:fake_llama> -DTRAIN=$<TARGET_FILE:fake_llama_train>
          -DTINY=$<TARGET_FILE:make_model> -DSRC=${CMAKE_CURRENT_SOURCE_DIR} -P ${CMAKE_CURRENT_SOURCE_DIR}/tests/voice.cmake)
add_test(NAME speak-command
  COMMAND ${CMAKE_COMMAND} -DMEDIATOROS=$<TARGET_FILE:mediatoros> -DPLAIN=$<TARGET_FILE:fake_llama> -DSRC=${CMAKE_CURRENT_SOURCE_DIR}
          -P ${CMAKE_CURRENT_SOURCE_DIR}/tests/speak.cmake)
add_test(NAME pictures-command
  COMMAND ${CMAKE_COMMAND} -DMEDIATOROS=$<TARGET_FILE:mediatoros> -DPLAIN=$<TARGET_FILE:fake_llama> -DTRAIN=$<TARGET_FILE:fake_llama_train>
          -DTINY=$<TARGET_FILE:make_model> -P ${CMAKE_CURRENT_SOURCE_DIR}/tests/pictures.cmake)
add_test(NAME wan-command
  COMMAND ${CMAKE_COMMAND} -DMEDIATOROS=$<TARGET_FILE:mediatoros> -DWANTOOL=$<TARGET_FILE:wan_time> -DPLAIN=$<TARGET_FILE:fake_llama>
          -P ${CMAKE_CURRENT_SOURCE_DIR}/tests/wan.cmake)

add_test(NAME args
  COMMAND ${CMAKE_COMMAND} -DMEDIATOROS=$<TARGET_FILE:mediatoros> -P ${CMAKE_CURRENT_SOURCE_DIR}/tests/args.cmake)
add_test(NAME daemon
  COMMAND ${CMAKE_COMMAND} -DMEDIATOROS=$<TARGET_FILE:mediatoros> -DSRC=${CMAKE_CURRENT_SOURCE_DIR}
          -P ${CMAKE_CURRENT_SOURCE_DIR}/tests/daemon.cmake)
# they use a model, and should not pause a training that is running here
set_tests_properties(run daemon PROPERTIES ENVIRONMENT "MEDIATOROS_BUSY_NAME=mediatoros-test")
