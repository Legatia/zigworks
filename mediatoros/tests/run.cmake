# `mediatoros run` for one second with the reference model: every request has to be
# answered, and the simulator has to say something next to it.
execute_process(COMMAND "${MEDIATOROS}" run --duration 1 --irate 3 --brate 2 --json
                TIMEOUT 110 RESULT_VARIABLE rc OUTPUT_VARIABLE out ERROR_VARIABLE err)
if(NOT rc EQUAL 0 OR NOT "${out}" MATCHES "\"real\":true,\"failed\":0.*\"real\":false"
   OR NOT "${out}" MATCHES "\"requests\":\\[{\"class\":\"[a-z]+\",\"arrives\":[0-9.e-]+,\"first\":[0-9.e-]+,\"done\":[0-9.e-]+}")
  message(FATAL_ERROR "run ended with ${rc}:\n${out}${err}")
endif()
