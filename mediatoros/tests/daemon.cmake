# End-to-end check of `mediatoros serve`: feed it a script of requests on stdin,
# then check the replies and the audit log.
set(audit "${CMAKE_CURRENT_BINARY_DIR}/daemon_audit.jsonl")
set(big "${CMAKE_CURRENT_BINARY_DIR}/daemon_big.jsonl")
file(REMOVE "${audit}")
if(CMAKE_HOST_WIN32)
  set(policy "${SRC}/examples/policy-windows.json")
  set(drive "C:")
else()
  set(policy "${SRC}/examples/policy.json")
  set(drive "")
endif()
set(script "${CMAKE_CURRENT_BINARY_DIR}/daemon_input.jsonl")
file(READ "${SRC}/tests/daemon_input.jsonl" text)
string(REPLACE "\"path\":\"/" "\"path\":\"${drive}/" text "${text}")
file(WRITE "${script}" "${text}")

execute_process(
  COMMAND "${MEDIATOROS}" serve --profile laptop-unified --agent assistant
          --policy "${policy}" --audit "${audit}"
  INPUT_FILE "${script}"
  OUTPUT_VARIABLE out ERROR_VARIABLE msg RESULT_VARIABLE rc)
if(NOT rc EQUAL 0)
  message(FATAL_ERROR "serve exited with ${rc}: ${msg}")
endif()
string(REGEX MATCHALL "\n" newlines "${out}")
list(LENGTH newlines n)
if(NOT n EQUAL 6)   # 7 requests + 1 blank line, of which the notification gets no reply
  message(FATAL_ERROR "expected 6 replies, got ${n}:\n${out}")
endif()
foreach(want
    "\"id\":1,\"result\":{\"server\":\"mediatoros\""
    "\"id\":2,\"result\":{\"content\":{\"name\":\"laptop-unified\""
    "\"id\":3,\"error\":{\"code\":-32001"
    "\"id\":null,\"error\":{\"code\":-32700"
    "\"id\":4,\"error\":{\"code\":-32002"
    "\"id\":5,\"result\":{\"content\":{\"model\":{\"name\":\"small-3b-q4\"")
  string(FIND "${out}" "${want}" pos)
  if(pos EQUAL -1)
    message(FATAL_ERROR "missing in output: ${want}\n${out}")
  endif()
endforeach()
string(FIND "${out}" "\"id\":null,\"result\"" pos)
if(NOT pos EQUAL -1)
  message(FATAL_ERROR "the notification was answered:\n${out}")
endif()

file(STRINGS "${audit}" audit_lines)
list(LENGTH audit_lines n)
if(NOT n EQUAL 4)   # one record per tools/call
  message(FATAL_ERROR "expected 4 audit records, got ${n}")
endif()

# a request over the 1 MiB line limit is refused and the daemon keeps going
string(REPEAT "x" 1100000 filler)
file(WRITE "${big}" "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"${filler}\"}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n")
execute_process(
  COMMAND "${MEDIATOROS}" serve --profile laptop-unified --agent assistant
          --policy "${policy}" --audit "${audit}" --no-model
  INPUT_FILE "${big}" OUTPUT_VARIABLE out ERROR_VARIABLE msg RESULT_VARIABLE rc)
if(NOT rc EQUAL 0)
  message(FATAL_ERROR "serve exited with ${rc} on an oversized request")
endif()
string(FIND "${out}" "request too large" a)
string(FIND "${out}" "\"id\":2,\"result\":{}" b)
if(a EQUAL -1 OR b EQUAL -1)
  message(FATAL_ERROR "oversized request not handled:\n${out}")
endif()

# NUL, 0x1A (end of file to Windows in text mode) and invalid UTF-8 each spoil
# only their own line; CRLF and a last line without a newline are fine
execute_process(
  COMMAND "${MEDIATOROS}" serve --profile laptop-unified --agent assistant
          --policy "${policy}" --audit "${audit}" --no-model
  INPUT_FILE "${SRC}/tests/daemon_rawbytes.bin" OUTPUT_VARIABLE out ERROR_VARIABLE msg RESULT_VARIABLE rc)
if(NOT rc EQUAL 0)
  message(FATAL_ERROR "serve exited with ${rc} on raw bytes")
endif()
string(REGEX MATCHALL "\"id\":[0-9]+,\"result\":{}" good "${out}")
string(REGEX MATCHALL "\"id\":null,\"error\":{\"code\":-32700" bad "${out}")
if(NOT "${good}" STREQUAL "\"id\":1,\"result\":{};\"id\":3,\"result\":{};\"id\":5,\"result\":{};\"id\":7,\"result\":{}")
  message(FATAL_ERROR "wrong set of answered requests:\n${out}")
endif()
list(LENGTH bad n)
if(NOT n EQUAL 4)
  message(FATAL_ERROR "expected 4 parse errors, got ${n}:\n${out}")
endif()

# a policy with a misspelled key stops the daemon from starting
set(slip "${CMAKE_CURRENT_BINARY_DIR}/daemon_slip.json")
file(WRITE "${slip}" "{\"agents\":[{\"name\":\"assistant\",\"grants\":[{\"capability\":\"fs.read\",\"scop\":\"/tmp\",\"effect\":\"allow\"}]}]}")
execute_process(COMMAND "${MEDIATOROS}" serve --profile laptop-unified --agent assistant --policy "${slip}" --no-model
                INPUT_FILE "${SRC}/tests/daemon_input.jsonl" RESULT_VARIABLE rc OUTPUT_VARIABLE out ERROR_VARIABLE msg)
string(FIND "${msg}" "scop" pos)
if(rc EQUAL 0 OR pos EQUAL -1 OR NOT "${out}" STREQUAL "")
  message(FATAL_ERROR "a misspelled policy key was not refused (exit ${rc}):\n${msg}\n${out}")
endif()

# so does a capability that no tool has: a "deny" on it would do nothing
file(WRITE "${slip}" "{\"agents\":[{\"name\":\"assistant\",\"grants\":[{\"capability\":\"fs.*\",\"effect\":\"allow\"},{\"capability\":\"fs.raed\",\"effect\":\"deny\"}]}]}")
execute_process(COMMAND "${MEDIATOROS}" serve --profile laptop-unified --agent assistant --policy "${slip}" --no-model
                INPUT_FILE "${SRC}/tests/daemon_input.jsonl" RESULT_VARIABLE rc OUTPUT_VARIABLE out ERROR_VARIABLE msg)
string(FIND "${msg}" "fs.raed" pos)
if(rc EQUAL 0 OR pos EQUAL -1)
  message(FATAL_ERROR "a grant for a capability nobody has was not refused (exit ${rc}):\n${msg}")
endif()

# bad start-up arguments fail cleanly
execute_process(COMMAND "${MEDIATOROS}" serve --profile laptop-unified --agent assistant
                RESULT_VARIABLE rc OUTPUT_QUIET ERROR_QUIET)
if(rc EQUAL 0)
  message(FATAL_ERROR "serve without a policy should fail")
endif()

# calls marked "ask" wait for a person, who answers from another process
set(dir "${CMAKE_CURRENT_BINARY_DIR}/daemon_approvals")
file(REMOVE_RECURSE "${dir}")
file(REMOVE "${audit}")
set(ask "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"infer.generate\",\"arguments\":{\"tokens\":[1,2,3],\"n_out\":2}}}\n")
file(WRITE "${script}" "${ask}${ask}")
execute_process(
  COMMAND "${MEDIATOROS}" serve --profile laptop-unified --agent assistant --policy "${policy}" --audit "${audit}"
          --approvals "${dir}" --approval-timeout 30
  COMMAND "${CMAKE_COMMAND}" -DMEDIATOROS=${MEDIATOROS} -DDIR=${dir} -P "${SRC}/tests/approver.cmake"
  INPUT_FILE "${script}" RESULTS_VARIABLE rcs OUTPUT_VARIABLE out ERROR_VARIABLE msg)
if(NOT "${rcs}" STREQUAL "0;0")
  message(FATAL_ERROR "approving failed (${rcs}):\n${msg}")
endif()
file(READ "${audit}" text)
if(NOT text MATCHES "\"decision\":\"approved\",\"detail\":\"ok\".*\"decision\":\"refused\"")
  message(FATAL_ERROR "wrong audit records after approvals:\n${text}")
endif()
