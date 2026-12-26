/* asm10: core_state_transition() with a digit-run fast path.
 *
 * The DFA of coremark/core_state.c is unchanged, including every
 * transition_count[] update and the string-pointer contract (on ',' the
 * pointer moves past the comma; on NUL it stays on the NUL; on INVALID the
 * offending byte has been consumed, exactly as the original `for` loop does).
 *
 * What changes is the shape of the loop, not the machine: the three states
 * whose digit edges are self-loops with *no* counter update (CORE_INT,
 * CORE_FLOAT, CORE_SCIENTIFIC) run a tight `str++`-only scan over the digit
 * run instead of re-dispatching once per digit.  In the stock code every digit
 * pays a full state dispatch (~8.6 instructions plus a serial
 * state -> branch-chain -> state recurrence); here a digit costs one
 * load/compare/increment in an address-only dependency chain.
 *
 * A table-driven form (state x char-class lookup) was tried first and
 * measured *worse*: it moved the counter index into a table entry, so every
 * byte paid a load-indexed counter update (~20 instructions/byte vs 8.6 for
 * the compiled switch, +700k instructions over the run).  See
 * reports/experiment/asm10-20261204.md.
 */
#include "coremark.h"

#define IS_DIGIT(c) (((ee_u8)((c) - '0')) < 10)

enum CORE_STATE
core_state_transition(ee_u8 **instr, ee_u32 *transition_count)
{
    ee_u8 *str = *instr;
    ee_u32 st = CORE_START;

    while (*str != 0 && st != CORE_INVALID)
    {
        ee_u8 c = *str;
        if (c == ',')
        {
            str++;
            break;
        }
        switch (st)
        {
            case CORE_START:
                if (IS_DIGIT(c))
                    st = CORE_INT;
                else if (c == '+' || c == '-')
                    st = CORE_S1;
                else if (c == '.')
                    st = CORE_FLOAT;
                else
                {
                    st = CORE_INVALID;
                    transition_count[CORE_INVALID]++;
                }
                transition_count[CORE_START]++;
                str++;
                break;
            case CORE_S1:
                if (IS_DIGIT(c))
                    st = CORE_INT;
                else if (c == '.')
                    st = CORE_FLOAT;
                else
                    st = CORE_INVALID;
                transition_count[CORE_S1]++;
                str++;
                break;
            case CORE_INT:
                if (IS_DIGIT(c))
                {
                    do
                    {
                        str++;
                    } while (IS_DIGIT(*str));
                }
                else
                {
                    if (c == '.')
                        st = CORE_FLOAT;
                    else
                        st = CORE_INVALID;
                    transition_count[CORE_INT]++;
                    str++;
                }
                break;
            case CORE_FLOAT:
                if (IS_DIGIT(c))
                {
                    do
                    {
                        str++;
                    } while (IS_DIGIT(*str));
                }
                else
                {
                    if (c == 'E' || c == 'e')
                        st = CORE_S2;
                    else
                        st = CORE_INVALID;
                    transition_count[CORE_FLOAT]++;
                    str++;
                }
                break;
            case CORE_S2:
                if (c == '+' || c == '-')
                    st = CORE_EXPONENT;
                else
                    st = CORE_INVALID;
                transition_count[CORE_S2]++;
                str++;
                break;
            case CORE_EXPONENT:
                if (IS_DIGIT(c))
                    st = CORE_SCIENTIFIC;
                else
                    st = CORE_INVALID;
                transition_count[CORE_EXPONENT]++;
                str++;
                break;
            case CORE_SCIENTIFIC:
                if (IS_DIGIT(c))
                {
                    do
                    {
                        str++;
                    } while (IS_DIGIT(*str));
                }
                else
                {
                    st = CORE_INVALID;
                    transition_count[CORE_INVALID]++;
                    str++;
                }
                break;
            default:
                str++;
                break;
        }
    }
    *instr = str;
    return (enum CORE_STATE)st;
}
