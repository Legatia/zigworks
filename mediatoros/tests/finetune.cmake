# Fine-tuning from the command line, with a toy in place of the library
# (fake_llama.c says what it learns). TRAIN is one that can train, PLAIN is one
# that cannot, as llama.cpp itself.
set(D "${CMAKE_CURRENT_BINARY_DIR}/finetune-test")
string(MD5 id "${D}")
set(ENV{MEDIATOROS_BUSY_NAME} "mediatoros-test-${id}") # not held up by other programs that use a model
file(REMOVE_RECURSE "${D}")
file(MAKE_DIRECTORY "${D}")
file(WRITE "${D}/toy.gguf" "GGUF....")
string(REPEAT "a" 6000 repeats)
string(REPEAT "ab" 3000 never)
string(REPEAT "X" 2000 breaks)
string(REPEAT "C" 2000 crashes)
set(repeats2 "${repeats}")
foreach(t repeats repeats2 never breaks crashes)
  file(WRITE "${D}/${t}.txt" "${${t}}")
endforeach()
file(WRITE "${D}/short.txt" "too short")
string(ASCII 233 latin1)
file(WRITE "${D}/latin1.txt" "caf${latin1}")

# Pairs whose answers only repeat a letter, which the toy can learn, while the
# questions never do; and such where only the questions repeat, which it is not
# to learn from.
set(good "")
set(asks "")
string(REPEAT "a" 40 many)
foreach(i RANGE 1 30)
  string(APPEND good "{\"question\": \"xy${i}?\", \"answer\": \"${many}\"}\n")
  string(APPEND asks "{\"question\": \"${many}${i}\", \"answer\": \"cb\"}\n")
endforeach()
file(WRITE "${D}/good.txt" "${good}")
file(WRITE "${D}/asks.txt" "${asks}")
file(WRITE "${D}/typo.txt" "${good}{\"question\": \"a\", \"anwser\": \"b\"}\n")
file(WRITE "${D}/few.txt" "{\"question\": \"a\", \"answer\": \"b\"}\n")

# finetune(TEXT WANTED_EXIT WANTED_WORDS [more arguments]); what it said is in ${all}
set(KIND --data)
set(RATE 0.004)
function(finetune text want_rc want)
  execute_process(COMMAND "${MEDIATOROS}" finetune --llama "${TRAIN}" --gguf "${D}/toy.gguf" ${KIND} "${D}/${text}.txt"
                          --out "${D}/${text}.gguf" --rate ${RATE} ${ARGN}
                  TIMEOUT 60 RESULT_VARIABLE rc OUTPUT_VARIABLE out ERROR_VARIABLE err)
  string(FIND "${out}${err}" "${want}" pos)
  if(NOT rc EQUAL want_rc OR pos EQUAL -1)
    message(FATAL_ERROR "finetune on ${text}: wanted ${want_rc} and \"${want}\", but got ${rc}:\n${out}${err}")
  endif()
  if(EXISTS "${D}/${text}.gguf.part")
    message(FATAL_ERROR "finetune on ${text} left ${text}.gguf.part behind")
  endif()
  if(want_rc EQUAL 0 AND NOT EXISTS "${D}/${text}.gguf" OR (want_rc GREATER 0 AND EXISTS "${D}/${text}.gguf"))
    message(FATAL_ERROR "finetune on ${text} ended with ${rc}: ${text}.gguf: it is there and should not be, or the other way round")
  endif()
  set(all "${out}${err}" PARENT_SCOPE)
endfunction()
set(ASK --prompt a)
function(generates library want)
  execute_process(COMMAND "${MEDIATOROS}" generate --llama "${library}" --gguf "${D}/toy.gguf" ${ASK} --n-out 6 ${ARGN}
                  TIMEOUT 60 RESULT_VARIABLE rc OUTPUT_VARIABLE out ERROR_VARIABLE err)
  if(NOT rc EQUAL 0 OR NOT "${out}" MATCHES "^${want}\n")
    message(FATAL_ERROR "generate ${ARGN}: wanted ${want}, but got ${rc}:\n${out}${err}")
  endif()
endfunction()

finetune(repeats 0 "use it with --adapter")
if(NOT "${all}" MATCHES "21 pieces to train on, 2 kept aside.*before +103.*after round 3 .*  kept\n.*up to round 3.*worse at other text")
  message(FATAL_ERROR "this is not how finetune should report:\n${all}")
endif()
generates("${PLAIN}" bcdefg)
generates("${PLAIN}" aaaaaa --adapter "${D}/repeats.gguf")

finetune(never 1 "nothing was kept")
finetune(breaks 1 "a training step failed: the library or the device gave no usable result: fake: device lost")
finetune(crashes 1 "stopped the program")
finetune(short 1 "too short to learn from and check with: 9 tokens, and at least 1025")
finetune(latin1 1 "not a text in UTF-8")
finetune(missing 1 "cannot read")
set(able "${TRAIN}")
set(TRAIN "${PLAIN}")
finetune(repeats2 1 "cannot fine-tune, as it has no function llama_lora_training_init")
set(TRAIN "${able}")

# questions and answers; after "<assistant>" the toy goes on with "?@AB"
set(KIND --pairs)
set(RATE 0.05)
finetune(good 0 "use it with --adapter and --question" --rounds 2)
if(NOT "${all}" MATCHES "27 pairs to train on, 3 kept aside.*answers aside.*Questions it was not trained on:\n  line 6\n    question     xy6[?]\n    your answer  ${many}\n    before       [?]@ABCDEF[A-Za-z]*.*\n    now          >>>>>>>>>*\n  line 16\n.*  line 26\n")
  message(FATAL_ERROR "this is not how finetune should report on pairs:\n${all}")
endif()
set(ASK --question xy)
generates("${PLAIN}" "[?]@ABCD")
generates("${PLAIN}" ">>>>>>" --adapter "${D}/good.gguf")
generates("${PLAIN}" "[?]@ABCD" --system "Be short.")
finetune(asks 1 "did not make the model better at questions")
finetune(typo 1 "typo.txt: line 31: \"anwser\" is not known here")
finetune(few 1 "1 pairs are too few")
set(KIND --data)

# what is there already is not touched
file(WRITE "${D}/mine.txt" "x")
file(WRITE "${D}/mine.gguf" "something of mine")
file(WRITE "${D}/other.gguf.part" "something of mine")
foreach(name mine.gguf other.gguf.part)
  string(REPLACE ".part" "" out "${name}")
  execute_process(COMMAND "${MEDIATOROS}" finetune --llama "${TRAIN}" --gguf "${D}/toy.gguf" --data "${D}/repeats.txt" --out "${D}/${out}"
                  TIMEOUT 60 RESULT_VARIABLE rc ERROR_VARIABLE err)
  set(mine "")
  if(EXISTS "${D}/${name}")
    file(READ "${D}/${name}" mine)
  endif()
  if(rc EQUAL 0 OR NOT "${err}" MATCHES "${name} exists already" OR NOT "${mine}" STREQUAL "something of mine")
    message(FATAL_ERROR "finetune touched ${name}: ${rc} ${err}")
  endif()
endforeach()

# It stops while a model is in use, and goes on after. The two run at the same
# time; each step and each token takes 60 ms.
file(REMOVE "${D}/repeats.gguf")
set(ENV{FAKE_WAIT_MS} 60)
execute_process(COMMAND "${MEDIATOROS}" finetune --llama "${TRAIN}" --gguf "${D}/toy.gguf" --data "${D}/repeats.txt"
                        --out "${D}/repeats.gguf" --rate 0.004
                COMMAND "${MEDIATOROS}" generate --llama "${PLAIN}" --gguf "${D}/toy.gguf" --prompt a --n-out 20
                TIMEOUT 100 RESULTS_VARIABLE rcs OUTPUT_VARIABLE out ERROR_VARIABLE err)
unset(ENV{FAKE_WAIT_MS})
if(NOT "${rcs}" STREQUAL "0;0" OR NOT "${err}" MATCHES "paused: a model is in use.*going on" OR NOT EXISTS "${D}/repeats.gguf")
  message(FATAL_ERROR "finetune did not give way: ${rcs}\n${out}${err}")
endif()
file(REMOVE_RECURSE "${D}")
