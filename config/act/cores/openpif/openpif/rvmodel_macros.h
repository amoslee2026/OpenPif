#ifndef _RVMODEL_MACROS_H
#define _RVMODEL_MACROS_H

/* RVMODEL macros for OPENPIF (models/model_v2/cmd/iss functional model).
 * SPDX-License-Identifier: Apache-2.0
 *
 * The model's memory map:
 *   RAM        0x8000_0000 .. 0xBFFF_FFFF
 *   UART TX    0x1000_0000 (byte store appends to the console buffer)
 *   tohost     the `tohost` symbol; a write ends the run (1 = pass, 3 = fail)
 */

#define RVMODEL_DATA_SECTION \
        .pushsection .tohost,"aw",@progbits;                \
        .balign 8; .global tohost; tohost: .dword 0;         \
        .balign 8; .global fromhost; fromhost: .dword 0;     \
        .popsection;

#define STANDARD_SM_SUPPORTED

##### STARTUP #####

/* Nothing to initialise: mxstatus.MM already resets to 1 in the model. */
/*#define RVMODEL_BOOT*/

##### TERMINATION #####

#define RVMODEL_HALT_PASS  \
  li x1, 1                ;\
  la t0, tohost           ;\
  write_tohost_pass:      ;\
    sw x1, 0(t0)          ;\
    sw x0, 4(t0)          ;\
  self_loop_pass:         ;\
    j self_loop_pass      ;

#define RVMODEL_HALT_FAIL \
  li x1, 3                ;\
  la t0, tohost           ;\
  write_tohost_fail:      ;\
    sw x1, 0(t0)          ;\
    sw x0, 4(t0)          ;\
  self_loop_fail:         ;\
    j self_loop_fail      ;

##### IO #####

.EQU UART_BASE_ADDR, 0x10000000
.EQU UART_THR, (UART_BASE_ADDR + 0)

#define RVMODEL_IO_INIT(_R1, _R2, _R3)

#define RVMODEL_IO_WRITE_STR(_R1, _R2, _R3, _STR_PTR) \
1:                          ;\
  lbu  _R1, 0(_STR_PTR)     ;\
  beqz _R1, 3f              ;\
  li   _R2, UART_THR        ;\
  sb   _R1, 0(_R2)          ;\
  addi _STR_PTR, _STR_PTR, 1;\
  j 1b                      ;\
3:

##### Access faults #####

/* Outside every mapped region of the model. */
#define RVMODEL_ACCESS_FAULT_ADDRESS 0x20000000

##### Interrupt Latency #####

#define RVMODEL_INTERRUPT_LATENCY 10

/* Cycles between "now" and the timer interrupt a test would arm.  This DUT
 * raises no timer interrupt at all (MEI/MTI/MSI/SEI/SSI/STI are all declared
 * false in openpif.yaml, and the functional model has no timer device), so no
 * generated test can reach the code that programs mtimecmp.  The macro is still
 * mandatory: tests/env/check_defines.h requires it whenever
 * STANDARD_SM_SUPPORTED (or S_SUPPORTED) is defined, and the final self-check
 * link fails to assemble without it.  10000 matches the value used by the
 * other ACT4 core configs. */
#define RVMODEL_TIMER_INT_SOON_DELAY 10000

/* No timer or interrupt controller is modelled, so RVMODEL_MTIME_ADDRESS,
 * RVMODEL_MTIMECMP_ADDRESS, RVMODEL_MSIP_ADDRESS, RVMODEL_SET_MSW_INT,
 * RVMODEL_CLR_MSW_INT, RVMODEL_SET_SSW_INT and RVMODEL_CLR_SSW_INT are left
 * undefined; ACT omits the tests that need them. */

#endif // _RVMODEL_MACROS_H
