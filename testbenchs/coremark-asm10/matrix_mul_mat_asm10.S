/* asm10: C = A*B kernels, 4-column j-blocking + 2-deep k unroll.
 *
 * ABI (unchanged CoreMark prototypes, MATDAT=s16, MATRES=s32):
 *   matrix_mul_matrix(N, C, A, B)             a0..a3
 *   matrix_mul_matrix_bitextract(N, C, A, B)  a0..a3
 *   matrix_mul_const(N, C, A, val)            a0..a3
 *   matrix_add_const(N, A, val)               a0..a2
 *   matrix_mul_vect(N, C, A, B)               a0..a3
 *
 * Difference vs the C code / asm9: the i-k-j order reads B[k][j..j+3] as one
 * contiguous 8-byte halfword group per k step (one address increment per k
 * instead of one per column) and keeps 4 independent 32-bit accumulators, so
 * the k-loop carries 5 loads / 8 MACs instead of asm9's 2 loads per single
 * MAC.  Integer adds are mod 2^32 either way, so re-association of the
 * accumulation is bit-exact; multiplication operands and their signed
 * extension are unchanged.
 *
 * BITEXT product: bit_extract(tmp,2,4) * bit_extract(tmp,5,7); the >>2 / >>5
 * are arithmetic shifts in C, but the following 0xf / 0x7f masks make the
 * logical-shift form bit-identical, which is what is issued here.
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

/* ---------------------------------------------------------------- C = A*B */
    .globl  matrix_mul_matrix
    .type   matrix_mul_matrix, @function
matrix_mul_matrix:
    beqz    a0, 9f
    PUSH_S
    mv      s0, a0                  /* N */
    mv      s1, a1                  /* C row cursor, += N*4 per row */
    mv      s2, a2                  /* A row cursor, += N*2 per row */
    mv      s3, a3                  /* B */
    slli    s4, s0, 1               /* N*2 */
    slli    s5, s0, 2               /* N*4 */
    slli    s11, s4, 1              /* 2*(N*2): k-pair pointer step */
    li      s6, 0                   /* i */
1:  li      s7, 0                   /* j */
2:  sub     t6, s0, s7
    li      t5, 4
    blt     t6, t5, 6f              /* <4 columns left -> tail */
    slli    t6, s7, 1
    add     s9, s3, t6              /* pB = B + j*2      (row k)   */
    add     s10, s9, s4             /* qB = pB + N*2     (row k+1) */
    li      t0, 0
    li      t1, 0
    li      t2, 0
    li      t3, 0
    mv      s8, s2                  /* pA = Arow */
    srli    t6, s0, 1               /* N/2 k-pairs */
    beqz    t6, 4f
3:  lh      t4, 0(s8)               /* A[k]   */
    lh      t5, 2(s8)               /* A[k+1] */
    lh      a0, 0(s9)
    lh      a1, 2(s9)
    lh      a2, 4(s9)
    lh      a3, 6(s9)
    lh      a4, 0(s10)
    lh      a5, 2(s10)
    lh      a6, 4(s10)
    lh      a7, 6(s10)
    mulw    a0, t4, a0
    mulw    a1, t4, a1
    mulw    a2, t4, a2
    mulw    a3, t4, a3
    mulw    a4, t5, a4
    mulw    a5, t5, a5
    mulw    a6, t5, a6
    mulw    a7, t5, a7
    addw    t0, t0, a0
    addw    t1, t1, a1
    addw    t2, t2, a2
    addw    t3, t3, a3
    addw    t0, t0, a4
    addw    t1, t1, a5
    addw    t2, t2, a6
    addw    t3, t3, a7
    addi    s8, s8, 4
    add     s9, s9, s11
    add     s10, s10, s11
    addi    t6, t6, -1
    bnez    t6, 3b
4:  andi    t5, s0, 1
    beqz    t5, 5f
    lh      t4, 0(s8)
    lh      a0, 0(s9)
    lh      a1, 2(s9)
    lh      a2, 4(s9)
    lh      a3, 6(s9)
    mulw    a0, t4, a0
    mulw    a1, t4, a1
    mulw    a2, t4, a2
    mulw    a3, t4, a3
    addw    t0, t0, a0
    addw    t1, t1, a1
    addw    t2, t2, a2
    addw    t3, t3, a3
5:  sw      t0, 0(s1)
    sw      t1, 4(s1)
    sw      t2, 8(s1)
    sw      t3, 12(s1)
    addi    s1, s1, 16
    addi    s7, s7, 4
    j       2b
6:  beqz    t6, 8f                  /* remaining single columns */
    slli    t6, s7, 1
    add     s9, s3, t6
    li      t0, 0
    mv      s8, s2
    mv      t6, s0
7:  lh      t4, 0(s8)
    lh      a0, 0(s9)
    mulw    a0, t4, a0
    addw    t0, t0, a0
    addi    s8, s8, 2
    add     s9, s9, s4
    addi    t6, t6, -1
    bnez    t6, 7b
    sw      t0, 0(s1)
    addi    s1, s1, 4
    addi    s7, s7, 1
    sub     t6, s0, s7
    bnez    t6, 6b
8:  addi    s6, s6, 1
    add     s2, s2, s4
    blt     s6, s0, 1b
    POP_S
9:  ret
    .size   matrix_mul_matrix, . - matrix_mul_matrix

/* ------------------------------------------------- C = BITEXT(A*B) product */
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
1:  li      s7, 0
2:  sub     t6, s0, s7
    li      t5, 4
    blt     t6, t5, 6f
    slli    t6, s7, 1
    add     s9, s3, t6
    li      t0, 0
    li      t1, 0
    li      t2, 0
    li      t3, 0
    mv      s8, s2
    mv      t6, s0
3:  lh      t4, 0(s8)               /* A[k] */
    lh      a0, 0(s9)
    lh      a1, 2(s9)
    lh      a2, 4(s9)
    lh      a3, 6(s9)
    mulw    a0, t4, a0
    srliw   a4, a0, 2
    andi    a4, a4, 0xf
    srliw   a5, a0, 5
    andi    a5, a5, 0x7f
    mulw    a4, a4, a5
    addw    t0, t0, a4
    mulw    a1, t4, a1
    srliw   a4, a1, 2
    andi    a4, a4, 0xf
    srliw   a5, a1, 5
    andi    a5, a5, 0x7f
    mulw    a4, a4, a5
    addw    t1, t1, a4
    mulw    a2, t4, a2
    srliw   a4, a2, 2
    andi    a4, a4, 0xf
    srliw   a5, a2, 5
    andi    a5, a5, 0x7f
    mulw    a4, a4, a5
    addw    t2, t2, a4
    mulw    a3, t4, a3
    srliw   a4, a3, 2
    andi    a4, a4, 0xf
    srliw   a5, a3, 5
    andi    a5, a5, 0x7f
    mulw    a4, a4, a5
    addw    t3, t3, a4
    addi    s8, s8, 2
    add     s9, s9, s4
    addi    t6, t6, -1
    bnez    t6, 3b
4:  sw      t0, 0(s1)
    sw      t1, 4(s1)
    sw      t2, 8(s1)
    sw      t3, 12(s1)
    addi    s1, s1, 16
    addi    s7, s7, 4
    j       2b
6:  beqz    t6, 8f
    slli    t6, s7, 1
    add     s9, s3, t6
    li      t0, 0
    mv      s8, s2
    mv      t6, s0
7:  lh      t4, 0(s8)
    lh      a0, 0(s9)
    mulw    a0, t4, a0
    srliw   a4, a0, 2
    andi    a4, a4, 0xf
    srliw   a5, a0, 5
    andi    a5, a5, 0x7f
    mulw    a4, a4, a5
    addw    t0, t0, a4
    addi    s8, s8, 2
    add     s9, s9, s4
    addi    t6, t6, -1
    bnez    t6, 7b
    sw      t0, 0(s1)
    addi    s1, s1, 4
    addi    s7, s7, 1
    sub     t6, s0, s7
    bnez    t6, 6b
8:  addi    s6, s6, 1
    add     s2, s2, s4
    blt     s6, s0, 1b
    POP_S
9:  ret
    .size   matrix_mul_matrix_bitextract, . - matrix_mul_matrix_bitextract

