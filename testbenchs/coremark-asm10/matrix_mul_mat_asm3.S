/* asm3 (asm9 fixture): matrix kernels with j-pair blocking (2 output columns per
 * k-iteration), reusing each A load for two B loads -> halves A traffic and
 * gives two independent accumulate chains.
 * Experiment only (non-CoreMark).
 * ABI: a0=N, a1=C, a2=A, a3=B; MATDAT=s16, MATRES=s32; s0-s11 preserved.
 */
    .macro PUSH_S
    addi    sp, sp, -96
    sd      s0,  0(sp)
    sd      s1,  8(sp)
    sd      s2, 16(sp)
    sd      s3, 24(sp)
    sd      s4, 32(sp)
    sd      s5, 40(sp)
    sd      s6, 48(sp)
    sd      s7, 56(sp)
    sd      s8, 64(sp)
    sd      s9, 72(sp)
    sd      s10, 80(sp)
    sd      s11, 88(sp)
    .endm
    .macro POP_S
    ld      s0,  0(sp)
    ld      s1,  8(sp)
    ld      s2, 16(sp)
    ld      s3, 24(sp)
    ld      s4, 32(sp)
    ld      s5, 40(sp)
    ld      s6, 48(sp)
    ld      s7, 56(sp)
    ld      s8, 64(sp)
    ld      s9, 72(sp)
    ld      s10, 80(sp)
    ld      s11, 88(sp)
    addi    sp, sp, 96
    .endm

    .section .text.matrix_asm, "ax", @progbits
    .globl  matrix_mul_matrix
    .type   matrix_mul_matrix, @function
matrix_mul_matrix:
    beqz    a0, 9f
    PUSH_S
    mv      s0, a0
    mv      s1, a1
    mv      s2, a2
    mv      s3, a3
    slli    s4, s0, 1           /* N*2 */
    slli    s5, s0, 2           /* N*4 */
    li      s6, 0               /* i */
1:  mulw    t0, s6, s5
    add     s7, s1, t0          /* Crow */
    mulw    t0, s6, s4
    add     s8, s2, t0          /* Arow */
    li      s9, 0               /* j */
    /* pairs = N/2 */
    srli    s10, s0, 1
    beqz    s10, 3f
2:  slli    t4, s9, 1
    add     t4, s3, t4          /* Bcol = B + j*2 */
    li      t0, 0               /* acc j */
    li      t1, 0               /* acc j+1 */
    mv      t3, s8              /* a_ptr */
    li      t2, 0               /* k */
21: lh      t5, 0(t3)
    lh      t6, 0(t4)
    mulw    t6, t5, t6
    addw    t0, t0, t6
    lh      t6, 2(t4)
    mulw    t6, t5, t6
    addw    t1, t1, t6
    addi    t3, t3, 2
    add     t4, t4, s4
    addi    t2, t2, 1
    blt     t2, s0, 21b
    sw      t0, 0(s7)
    sw      t1, 4(s7)
    addi    s7, s7, 8
    addi    s9, s9, 2
    addi    s10, s10, -1
    bnez    s10, 2b
3:  andi    t0, s0, 1           /* odd tail: one column */
    beqz    t0, 8f
    slli    t4, s9, 1
    add     t4, s3, t4
    li      t0, 0
    mv      t3, s8
    li      t2, 0
31: lh      t5, 0(t3)
    lh      t6, 0(t4)
    mulw    t6, t5, t6
    addw    t0, t0, t6
    addi    t3, t3, 2
    add     t4, t4, s4
    addi    t2, t2, 1
    blt     t2, s0, 31b
    sw      t0, 0(s7)
8:  addi    s6, s6, 1
    blt     s6, s0, 1b
    POP_S
9:  ret
    .size   matrix_mul_matrix, . - matrix_mul_matrix

    .globl  matrix_mul_matrix_bitextract
    .type   matrix_mul_matrix_bitextract, @function
matrix_mul_matrix_bitextract:
    beqz    a0, 9f
    PUSH_S
    mv      s0, a0
    mv      s1, a1
    mv      s2, a2
    mv      s3, a3
    slli    s4, s0, 1
    slli    s5, s0, 2
    li      s6, 0
1:  mulw    t0, s6, s5
    add     s7, s1, t0
    mulw    t0, s6, s4
    add     s8, s2, t0
    li      s9, 0
    srli    s10, s0, 1
    beqz    s10, 3f
2:  slli    t4, s9, 1
    add     t4, s3, t4
    li      t0, 0
    li      t1, 0
    mv      t3, s8
    li      t2, 0
21: lh      t5, 0(t3)
    lh      t6, 0(t4)
    mulw    t6, t5, t6
    sraiw   s11, t6, 2
    andi    s11, s11, 0xF
    sraiw   t6, t6, 5
    andi    t6, t6, 0x7F
    mulw    s11, s11, t6
    addw    t0, t0, s11
    lh      t6, 2(t4)
    mulw    t6, t5, t6
    sraiw   s11, t6, 2
    andi    s11, s11, 0xF
    sraiw   t6, t6, 5
    andi    t6, t6, 0x7F
    mulw    s11, s11, t6
    addw    t1, t1, s11
    addi    t3, t3, 2
    add     t4, t4, s4
    addi    t2, t2, 1
    blt     t2, s0, 21b
    sw      t0, 0(s7)
    sw      t1, 4(s7)
    addi    s7, s7, 8
    addi    s9, s9, 2
    addi    s10, s10, -1
    bnez    s10, 2b
3:  andi    t0, s0, 1
    beqz    t0, 8f
    slli    t4, s9, 1
    add     t4, s3, t4
    li      t0, 0
    mv      t3, s8
    li      t2, 0
31: lh      t5, 0(t3)
    lh      t6, 0(t4)
    mulw    t6, t5, t6
    sraiw   s11, t6, 2
    andi    s11, s11, 0xF
    sraiw   t6, t6, 5
    andi    t6, t6, 0x7F
    mulw    s11, s11, t6
    addw    t0, t0, s11
    addi    t3, t3, 2
    add     t4, t4, s4
    addi    t2, t2, 1
    blt     t2, s0, 31b
    sw      t0, 0(s7)
8:  addi    s6, s6, 1
    blt     s6, s0, 1b
    POP_S
9:  ret
    .size   matrix_mul_matrix_bitextract, . - matrix_mul_matrix_bitextract
