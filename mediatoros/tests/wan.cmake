# Training a model that makes video, from the command line. In place of a
# real Wan, the small one tests/wan_time.c makes (four blocks, 256 wide), and
# in place of what a picture coder and a text reader give, numbers of chance:
# `wan_time lesson` writes them, laid out in the ways the command takes and in
# ways it has to refuse. The same tool does the same training through the same
# engine when told every size by hand, so what the command writes is held
# against what the tool writes, byte for byte.
set(D "${CMAKE_CURRENT_BINARY_DIR}/wan-test")
string(MD5 id "${D}")
set(ENV{MEDIATOROS_BUSY_NAME} "mediatoros-test-${id}") # not held up by other programs that use a model
file(REMOVE_RECURSE "${D}")
file(MAKE_DIRECTORY "${D}")
execute_process(COMMAND "${WANTOOL}" lesson "${D}" TIMEOUT 120 RESULT_VARIABLE rc OUTPUT_VARIABLE out ERROR_VARIABLE err)
if(NOT rc EQUAL 0)
  message(FATAL_ERROR "wan_time lesson ended with ${rc}:\n${out}${err}")
endif()
set(SMALL "${D}/small.safetensors")
set(MODEL --wan "${SMALL}" --threads 2)

# tune(WANTED_EXIT WANTED_WORDS arguments of finetune...); what it said is in ${all}
function(tune want_rc want)
  execute_process(COMMAND "${MEDIATOROS}" finetune ${ARGN} TIMEOUT 600 RESULT_VARIABLE rc OUTPUT_VARIABLE out ERROR_VARIABLE err)
  string(FIND "${out}${err}" "${want}" pos)
  if(NOT rc EQUAL want_rc OR pos EQUAL -1)
    message(FATAL_ERROR "mediatoros finetune ${ARGN}: wanted ${want_rc} and \"${want}\", but got ${rc}:\n${out}${err}")
  endif()
  set(all "${out}${err}" PARENT_SCOPE)
endfunction()

# The same lesson through the tool, which is told the sizes: FRAMES ROWS COLUMNS CLIPS TEXT STEPS OUT and its options.
function(tool)
  execute_process(COMMAND "${WANTOOL}" learn "${SMALL}" ${ARGN} --threads 2 TIMEOUT 600 RESULT_VARIABLE rc OUTPUT_VARIABLE out ERROR_VARIABLE err)
  if(NOT rc EQUAL 0)
    message(FATAL_ERROR "wan_time learn ${ARGN} ended with ${rc}:\n${out}${err}")
  endif()
endfunction()

function(same a b)
  foreach(end "" ".optimizer")
    execute_process(COMMAND "${CMAKE_COMMAND}" -E compare_files "${D}/${a}${end}" "${D}/${b}${end}" RESULT_VARIABLE rc)
    if(NOT rc EQUAL 0)
      message(FATAL_ERROR "${a}${end} and ${b}${end} are not the same file, or one of them is not there")
    endif()
  endforeach()
endfunction()

function(other a b)
  execute_process(COMMAND "${CMAKE_COMMAND}" -E compare_files "${D}/${a}" "${D}/${b}" RESULT_VARIABLE rc OUTPUT_QUIET ERROR_QUIET)
  if(rc EQUAL 0 OR NOT EXISTS "${D}/${a}" OR NOT EXISTS "${D}/${b}")
    message(FATAL_ERROR "${a} and ${b} are the same file and should differ, or one of them is not there")
  endif()
endfunction()

# Nothing of a run is left half written, and a run that was refused left nothing.
function(tidy)
  file(GLOB parts "${D}/*.part")
  if(parts OR EXISTS "${D}/no.safetensors" OR EXISTS "${D}/no.safetensors.optimizer")
    message(FATAL_ERROR "left behind: ${parts}, or no.safetensors, which no run should have written")
  endif()
endfunction()

function(said)
  foreach(words ${ARGN})
    string(FIND "${all}" "${words}" pos)
    if(pos EQUAL -1)
      message(FATAL_ERROR "\"${words}\" is not in what it said:\n${all}")
    endif()
  endforeach()
endfunction()

# ---- clips, one text for all: the sizes come out of the clips' file ----------
tune(0 "/a.safetensors is an adapter (LoRA)" ${MODEL} --clips "${D}/clips.npy" --texts "${D}/text.npy" --out "${D}/a.safetensors" --steps 12 --held 1)
said("own engine for models that make video" "2 clips to learn from and 1 held back, 32 places each, one text for all of 5 rows; an adapter of rank 32, 0.9 million"
     "loss on the clips held back, before: " "step 10: loss " "step 12: loss " "loss on the clips held back, after: "
     "/a.safetensors and another --out, a later run goes on where this one stopped.")
if("${all}" MATCHES "going on from")
  message(FATAL_ERROR "a run from nothing says it goes on from something:\n${all}")
endif()
tool(2 8 8 "${D}/clips.npy" "${D}/text.npy" 12 "${D}/a-tool.safetensors" --held 1 --rank 32 --rate 0.0002 --seed 1)
same(a.safetensors a-tool.safetensors)
tidy()

# every option reaches the engine
tune(0 "is an adapter (LoRA)" ${MODEL} --clips "${D}/clips.npy" --texts "${D}/rows.npy" --out "${D}/b.safetensors" --steps 7 --rank 4 --blocks 2 --rate 0.003)
said("3 clips to learn from and 0 held back" "an adapter of rank 4, " "step 7: loss ")
if("${all}" MATCHES "held back, before")
  message(FATAL_ERROR "with nothing held back there is nothing to measure on:\n${all}")
endif()
tool(2 8 8 "${D}/clips.npy" "${D}/text.npy" 7 "${D}/b-tool.safetensors" --rank 4 --blocks 2 --rate 0.003 --seed 1)
same(b.safetensors b-tool.safetensors)
foreach(change "--rank;5" "--blocks;3" "--rate;0.002" "--steps;8" "--held;1")
  list(GET change 0 name)
  set(args --steps 7 --rank 4 --blocks 2 --rate 0.003)
  list(FIND args "${name}" at)
  if(at EQUAL -1)
    list(APPEND args ${change})
  else()
    list(REMOVE_AT args ${at})
    list(REMOVE_AT args ${at})
    list(APPEND args ${change})
  endif()
  file(REMOVE "${D}/b-other.safetensors" "${D}/b-other.safetensors.optimizer")
  tune(0 "is an adapter (LoRA)" ${MODEL} --clips "${D}/clips.npy" --texts "${D}/rows.npy" --out "${D}/b-other.safetensors" ${args})
  other(b.safetensors b-other.safetensors)
endforeach()

# another chance: other clips, times and noises, as the tool draws them for that seed
tune(0 "is an adapter (LoRA)" ${MODEL} --clips "${D}/clips.npy" --texts "${D}/text.npy" --out "${D}/seed.safetensors" --steps 12 --held 1 --seed 7)
tool(2 8 8 "${D}/clips.npy" "${D}/text.npy" 12 "${D}/seed-tool.safetensors" --held 1 --rate 0.0002 --seed 7)
same(seed.safetensors seed-tool.safetensors)
other(seed.safetensors a.safetensors)

# ---- going on: 12 steps and 6 more are the 18 of one run -----------------------
tune(0 "is an adapter (LoRA)" ${MODEL} --clips "${D}/clips.npy" --texts "${D}/text.npy" --out "${D}/more.safetensors" --steps 6 --held 1 --from "${D}/a.safetensors")
said("/a.safetensors after 12 steps, with what the optimizer remembered" "step 18: loss ")
tune(0 "is an adapter (LoRA)" ${MODEL} --clips "${D}/clips.npy" --texts "${D}/text.npy" --out "${D}/whole.safetensors" --steps 18 --held 1)
same(more.safetensors whole.safetensors)
other(more.safetensors a.safetensors)
# an adapter without the file beside it: the optimizer begins anew, and it is said
execute_process(COMMAND "${CMAKE_COMMAND}" -E copy "${D}/a.safetensors" "${D}/alone.safetensors")
tune(0 "is an adapter (LoRA)" ${MODEL} --clips "${D}/clips.npy" --texts "${D}/text.npy" --out "${D}/anew.safetensors" --steps 6 --held 1 --from "${D}/alone.safetensors")
said("/alone.safetensors.optimizer is not there, so the optimizer begins anew and the steps count from 1" "step 6: loss ")
other(anew.safetensors more.safetensors)
tidy()

# ---- a text for each clip, as the texts' file says ------------------------------
tune(0 "is an adapter (LoRA)" ${MODEL} --clips "${D}/clips.npy" --texts "${D}/texts.npy" --out "${D}/each.safetensors" --steps 9 --held 1)
said("2 clips to learn from and 1 held back, 32 places each, a text for each of 5 rows")
tool(2 8 8 "${D}/clips.npy" "${D}/texts.npy" 9 "${D}/each-tool.safetensors" --held 1 --rate 0.0002 --text-each 5)
same(each.safetensors each-tool.safetensors)

# ---- single pictures, with the text laid out as rows alone ----------------------
tune(0 "is an adapter (LoRA)" ${MODEL} --clips "${D}/pictures.npy" --texts "${D}/rows.npy" --out "${D}/pictures.safetensors" --steps 9 --held 2)
said("4 clips to learn from and 2 held back, 16 places each, one text for all of 5 rows")
tool(1 8 8 "${D}/pictures.npy" "${D}/text.npy" 9 "${D}/pictures-tool.safetensors" --held 2 --rate 0.0002)
same(pictures.safetensors pictures-tool.safetensors)
# as many rows as there are pictures, but one text all the same: it has no side for the texts
tune(0 "is an adapter (LoRA)" ${MODEL} --clips "${D}/pictures.npy" --texts "${D}/six-rows.npy" --out "${D}/six-rows.safetensors" --steps 2)
said("6 clips to learn from and 0 held back, 16 places each, one text for all of 6 rows")
tidy()

# ---- what is refused, before anything is written ---------------------------------
set(NO --out "${D}/no.safetensors" --steps 3)
set(GOOD --clips "${D}/clips.npy" --texts "${D}/text.npy")
function(refused want)
  tune(1 "${want}" ${ARGN})
  tidy()
endfunction()
refused("one-row.npy does not say how its clips are laid out" ${MODEL} --clips "${D}/one-row.npy" --texts "${D}/text.npy" ${NO})
refused("plain.bin does not say how its clips are laid out" ${MODEL} --clips "${D}/plain.bin" --texts "${D}/text.npy" ${NO})
refused("three-sides.npy does not say how its clips are laid out" ${MODEL} --clips "${D}/three-sides.npy" --texts "${D}/text.npy" ${NO})
refused("six-sides.npy does not say how its clips are laid out" ${MODEL} --clips "${D}/six-sides.npy" --texts "${D}/text.npy" ${NO})
refused("other-coder.npy is laid out as (3, 8, 4, 8, 8): 8 numbers to a place, where this model's picture coder gives 16"
        ${MODEL} --clips "${D}/other-coder.npy" --texts "${D}/text.npy" ${NO})
refused("clips of 2 frames, 3 rows and 32 columns" ${MODEL} --clips "${D}/uneven.npy" --texts "${D}/text.npy" ${NO})
refused("doubles.npy could not be read as numbers of 32 bits" ${MODEL} --clips "${D}/doubles.npy" --texts "${D}/text.npy" ${NO})
refused("nothing.npy could not be read as numbers of 32 bits" ${MODEL} --clips "${D}/nothing.npy" --texts "${D}/text.npy" ${NO})
refused("two-texts.npy holds 2 texts for 3 clips: one for all of them or one for each is needed" ${MODEL} --clips "${D}/clips.npy" --texts "${D}/two-texts.npy" ${NO})
refused("two-texts.npy holds 2 texts for 3 clips" ${MODEL} --clips "${D}/clips.npy" --texts "${D}/two-texts.npy" ${NO} --held 3) # the first thing wrong is the one said
refused("narrow-texts.npy is not a text of 10 rows of 512 numbers for each of the 3 clips" ${MODEL} --clips "${D}/clips.npy" --texts "${D}/narrow-texts.npy" ${NO})
refused("nothing.npy could not be read as numbers of 32 bits" ${MODEL} --clips "${D}/clips.npy" --texts "${D}/nothing.npy" ${NO})
refused("long-texts.npy has 513 rows to a text, where 512 are the most" ${MODEL} --clips "${D}/two-pictures.npy" --texts "${D}/long-texts.npy" ${NO})
refused("with at least one to learn from besides the 3 held back" ${MODEL} ${GOOD} ${NO} --held 3)
refused("/nothing.safetensors: the file cannot be opened" --wan "${D}/nothing.safetensors" ${GOOD} ${NO})
refused("/text.npy: not a safetensors file" ${MODEL} ${GOOD} ${NO} --from "${D}/text.npy")
refused("b.safetensors holds 40 tensors, where an adapter of this model's last 4 blocks has 80" ${MODEL} ${GOOD} ${NO} --from "${D}/b.safetensors")
refused("is no adapter of rank 8 for this model's last 4 blocks" ${MODEL} ${GOOD} ${NO} --rank 8 --from "${D}/a.safetensors")

# said at once, with no model looked at
refused("finetune --wan MODEL needs --clips FILE --texts FILE --out ADAPTER" ${MODEL} --clips "${D}/clips.npy" --texts "${D}/text.npy")
refused("finetune --wan MODEL needs --clips FILE --texts FILE --out ADAPTER" ${MODEL} --clips "${D}/clips.npy" ${NO})
refused("finetune --wan MODEL needs --clips FILE --texts FILE --out ADAPTER" ${MODEL} --texts "${D}/text.npy" ${NO})
refused("--steps needs to be 1 at least" ${MODEL} ${GOOD} --out "${D}/no.safetensors" --steps 0)
refused("--rank 1 to 256" ${MODEL} ${GOOD} ${NO} --rank 0)
refused("--rank 1 to 256" ${MODEL} ${GOOD} ${NO} --rank 257)
refused("--steps needs a whole number, not \"many\"" ${MODEL} ${GOOD} --out "${D}/no.safetensors" --steps many)
refused("--held needs a whole number, not \"-1\"" ${MODEL} ${GOOD} ${NO} --held -1)
foreach(rate 0 -0.001 1.5 fast 0.001x)
  refused("--rate needs a number above 0 and up to 1" ${MODEL} ${GOOD} ${NO} --rate "${rate}")
endforeach()
foreach(of_text --llama --gguf --data --pairs --rounds --ctx --engine --eyes)
  refused("${of_text} goes with a model that writes text, not with --wan" ${MODEL} ${GOOD} ${NO} ${of_text} 2)
endforeach()
foreach(of_video --clips --texts --steps --held --from --seed)
  refused("${of_video} goes with --wan MODEL, a model that makes video" --llama x --gguf y --data z --out "${D}/no.safetensors" ${of_video} 2)
endforeach()
tune(2 "\"--temp\" is not something" ${MODEL} ${GOOD} ${NO} --temp 2) # another command has it
refused("--seed needs a whole number, not \"-1\"" ${MODEL} ${GOOD} ${NO} --seed -1)
tune(2 "--rate needs a value" ${MODEL} ${GOOD} ${NO} --rate)
tidy()
string(REPEAT "a" 1001 long)
refused("the name for --out no longer than 1000" ${MODEL} ${GOOD} --out "${long}" --steps 3)

# nothing is written over: neither an adapter that is there, nor what an optimizer remembers
file(SHA256 "${D}/a.safetensors" before)
refused("a.safetensors exists already" ${MODEL} ${GOOD} --out "${D}/a.safetensors" --steps 3)
file(WRITE "${D}/taken.safetensors.optimizer" "something of the owner's")
refused("taken.safetensors.optimizer exists already" ${MODEL} ${GOOD} --out "${D}/taken.safetensors" --steps 3)
file(SHA256 "${D}/a.safetensors" after)
file(READ "${D}/taken.safetensors.optimizer" kept)
if(NOT before STREQUAL after OR NOT kept STREQUAL "something of the owner's" OR EXISTS "${D}/taken.safetensors")
  message(FATAL_ERROR "a run that was refused changed a file that was there, or wrote taken.safetensors")
endif()

# ---- it stops while a model is in use, and goes on after ---------------------------
# The two run at the same time: a toy model (fake_llama.c) writes twenty
# tokens of 150 ms each, which is three seconds of a model in use.
file(WRITE "${D}/toy.gguf" "GGUF....")
set(ENV{FAKE_WAIT_MS} 150)
execute_process(COMMAND "${MEDIATOROS}" finetune ${MODEL} --clips "${D}/pictures.npy" --texts "${D}/rows.npy" --out "${D}/gave-way.safetensors" --steps 150
                COMMAND "${MEDIATOROS}" generate --llama "${PLAIN}" --gguf "${D}/toy.gguf" --prompt a --n-out 20
                TIMEOUT 600 RESULTS_VARIABLE rcs OUTPUT_VARIABLE out ERROR_VARIABLE err)
unset(ENV{FAKE_WAIT_MS})
if(NOT "${rcs}" STREQUAL "0;0" OR NOT "${err}" MATCHES "paused: a model is in use.*going on" OR NOT EXISTS "${D}/gave-way.safetensors")
  message(FATAL_ERROR "finetune --wan did not give way: ${rcs}\n${out}${err}")
endif()
tidy()

# ---- a run that fails late keeps what it had --------------------------------------
# Of the forty pictures in late.npy one cannot be learned from, and the steps
# come to it first after the fiftieth, when the adapter has been written once.
tune(1 "late.safetensors is complete, and holds what was learned up to its last fiftieth step; --from goes on from it"
     ${MODEL} --clips "${D}/late.npy" --texts "${D}/rows.npy" --out "${D}/late.safetensors" --steps 60)
said("step 50: loss " "the numbers ran away")
if("${all}" MATCHES "step 60: loss|is an adapter \\(LoRA\\)")
  message(FATAL_ERROR "a run that failed says it went through:\n${all}")
endif()
tidy()
tune(0 "is an adapter (LoRA)" ${MODEL} --clips "${D}/pictures.npy" --texts "${D}/rows.npy" --out "${D}/later.safetensors" --steps 2 --from "${D}/late.safetensors")
said("/late.safetensors after 50 steps, with what the optimizer remembered" "step 52: loss ")
# and one that fails before anything was written says nothing of an adapter
tune(1 "the numbers ran away" ${MODEL} --clips "${D}/runaway.npy" --texts "${D}/rows.npy" --out "${D}/early.safetensors" --steps 60)
if("${all}" MATCHES "is complete" OR EXISTS "${D}/early.safetensors")
  message(FATAL_ERROR "a run that failed before its fiftieth step speaks of an adapter, or wrote one:\n${all}")
endif()
tidy()
