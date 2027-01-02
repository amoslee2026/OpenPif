/* asm10: element-wise matrix kernels (mul_const / add_const / mul_vect).
 *
 * Same semantics as coremark/core_matrix.c: `C[i] = (s32)A[i] * (s32)val`,
 * `A[i] += val` in s16 (wrapping mod 2^16, as the C `s16 += s16` does) and
 * `C[i] = sum_j A[i][j] * B[j]` with 32-bit wrapping adds.  Four elements per
 * iteration so the loads batch and the loop overhead amortises.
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

/* ------------------------------------------------------ C[i] = A[i][j]*val */
    .globl  matrix_mul_const
    .type   matrix_mul_const, @function
matrix_mul_const:
    mulw    t6, a0, a0              /* N*N elements */
    beqz    t6, 9f
    srli    t5, t6, 2
    beqz    t5, 8f
1:  lh      t0, 0(a2)
    lh      t1, 2(a2)
    lh      t2, 4(a2)
    lh      t3, 6(a2)
    mulw    t0, t0, a3
    mulw    t1, t1, a3
    mulw    t2, t2, a3
    mulw    t3, t3, a3
    sw      t0, 0(a1)
    sw      t1, 4(a1)
    sw      t2, 8(a1)
    sw      t3, 12(a1)
    addi    a1, a1, 16
    addi    a2, a2, 8
    addi    t5, t5, -1
    bnez    t5, 1b
8:  andi    t6, t6, 3
    beqz    t6, 9f
7:  lh      t0, 0(a2)
    mulw    t0, t0, a3
    sw      t0, 0(a1)
    addi    a1, a1, 4
    addi    a2, a2, 2
    addi    t6, t6, -1
    bnez    t6, 7b
9:  ret
    .size   matrix_mul_const, . - matrix_mul_const

/* --------------------------------------------------------- A[i] += val s16 */
    .globl  matrix_add_const
    .type   matrix_add_const, @function
matrix_add_const:
    mulw    t6, a0, a0
    beqz    t6, 9f
    srli    t5, t6, 2
    beqz    t5, 8f
1:  lh      t0, 0(a1)
    lh      t1, 2(a1)
    lh      t2, 4(a1)
    lh      t3, 6(a1)
    add     t0, t0, a2
    add     t1, t1, a2
    add     t2, t2, a2
    add     t3, t3, a2
    sh      t0, 0(a1)
    sh      t1, 2(a1)
    sh      t2, 4(a1)
    sh      t3, 6(a1)
    addi    a1, a1, 8
    addi    t5, t5, -1
    bnez    t5, 1b
8:  andi    t6, t6, 3
    beqz    t6, 9f
7:  lh      t0, 0(a1)
    add     t0, t0, a2
    sh      t0, 0(a1)
    addi    a1, a1, 2
    addi    t6, t6, -1
    bnez    t6, 7b
9:  ret
    .size   matrix_add_const, . - matrix_add_const

/* ----------------------------------------------- C[i] = sum_j A[i][j]*B[j] */
    .globl  matrix_mul_vect
    .type   matrix_mul_vect, @function
matrix_mul_vect:
    beqz    a0, 9f
    PUSH_S
    mv      s0, a0                  /* N */
    mv      s1, a1                  /* C */
    mv      s2, a2                  /* A row cursor */
    mv      s3, a3                  /* B */
    slli    s4, s0, 1               /* N*2 */
    mv      s5, s0                  /* rows left */
1:  mv      s8, s2                  /* pA */
    mv      s9, s3                  /* pB */
    li      t0, 0
    srli    s6, s0, 2
    beqz    s6, 3f
2:  lh      t1, 0(s8)
    lh      t2, 2(s8)
    lh      t3, 4(s8)
    lh      t4, 6(s8)
    lh      t5, 0(s9)
    lh      a0, 2(s9)
    lh      a1, 4(s9)
    lh      a2, 6(s9)
    mulw    t1, t1, t5
    mulw    t2, t2, a0
    mulw    t3, t3, a1
    mulw    t4, t4, a2
    addw    t0, t0, t1
    addw    t0, t0, t2
    addw    t0, t0, t3
    addw    t0, t0, t4
    addi    s8, s8, 8
    addi    s9, s9, 8
    addi    s6, s6, -1
    bnez    s6, 2b
3:  andi    s6, s0, 3
    beqz    s6, 5f
4:  lh      t1, 0(s8)
    lh      t2, 0(s9)
    mulw    t1, t1, t2
    addw    t0, t0, t1
    addi    s8, s8, 2
    addi    s9, s9, 2
    addi    s6, s6, -1
    bnez    s6, 4b
5:  sw      t0, 0(s1)
    addi    s1, s1, 4
    add     s2, s2, s4
    addi    s5, s5, -1
    bnez    s5, 1b
    POP_S
9:  ret
    .size   matrix_mul_vect, . - matrix_mul_vect

    .section .note.GNU-stack, "", @progbits
