; Auto-generated from disassembled boot/obj_aarch64_production/el2_boot.o
; and vendor/nakedcore/build/obj_baremetal_multicore/boot_entry.o (<_start_common> + <nc_lock_trampoline_ro_nx>)
(set-logic QF_BV)

(declare-const arm_idx (_ BitVec 64))
(declare-const arm_rx_start (_ BitVec 64))
(declare-const arm_rx_end (_ BitVec 64))
(declare-const arm_ro_start (_ BitVec 64))
(declare-const arm_ro_end (_ BitVec 64))
(declare-const arm_bsp_guard (_ BitVec 64))
(declare-const arm_ap_guard (_ BitVec 64))

(assert (bvult arm_idx #x0000000000001000))
(assert (= (bvand arm_rx_start  #x0000000000000fff) #x0000000000000000))
(assert (= (bvand arm_rx_end    #x0000000000000fff) #x0000000000000000))
(assert (= (bvand arm_ro_start  #x0000000000000fff) #x0000000000000000))
(assert (= (bvand arm_ro_end    #x0000000000000fff) #x0000000000000000))
(assert (= (bvand arm_bsp_guard #x0000000000000fff) #x0000000000000000))
(assert (= (bvand arm_ap_guard  #x0000000000000fff) #x0000000000000000))
(assert (bvult arm_rx_start arm_rx_end))
(assert (bvule arm_rx_end arm_ro_start))
(assert (bvult arm_ro_start arm_ro_end))
(assert (bvuge arm_bsp_guard arm_ro_end))
(assert (bvugt arm_ap_guard arm_bsp_guard))

(define-fun arm_pa () (_ BitVec 64)
  (bvadd #x0000000040000000 (bvshl arm_idx #x000000000000000c)))

(define-fun arm_l3_pte () (_ BitVec 64)
  (ite (= arm_pa arm_bsp_guard) #x0000000000000000
  (ite (= arm_pa arm_ap_guard)  #x0000000000000000
  (ite (bvult arm_pa arm_rx_start) (bvor arm_pa #x0040000000000747)
  (ite (bvult arm_pa arm_rx_end)   (bvor arm_pa #x00000000000007c7)
  (ite (bvult arm_pa arm_ro_start) (bvor arm_pa #x0040000000000747)
  (ite (bvult arm_pa arm_ro_end)   (bvor arm_pa #x00400000000007c7)
                                   (bvor arm_pa #x0040000000000747))))))))

(define-fun arm_sctlr_el2 () (_ BitVec 64)
  (bvor #x0000000030c50830 #x000000000008100d))

(define-fun arm_valid ( (pte (_ BitVec 64)) ) Bool (= ((_ extract 0 0) pte) #b1))
(define-fun arm_writable ( (pte (_ BitVec 64)) ) Bool
  (and (arm_valid pte) (= ((_ extract 7 7) pte) #b0)))
(define-fun arm_executable ( (pte (_ BitVec 64)) ) Bool
  (and (arm_valid pte) (= ((_ extract 54 54) pte) #b0)))

(declare-const l2_idx (_ BitVec 64))
(assert (and (bvuge l2_idx #x0000000000000001) (bvult l2_idx #x0000000000000200)))
(define-fun arm_l2_mmio_pte () (_ BitVec 64)
  (bvor (bvshl l2_idx #x0000000000000015) #x0040000000000441))
(define-fun arm_l2_dram_pte () (_ BitVec 64)
  (bvor (bvadd #x0000000040000000 (bvshl l2_idx #x0000000000000015)) #x0040000000000745))

(declare-const x86_idx (_ BitVec 64))
(declare-const x86_rx_start (_ BitVec 64))
(declare-const x86_rx_end (_ BitVec 64))
(declare-const x86_ro_start (_ BitVec 64))
(declare-const x86_ro_end (_ BitVec 64))
(declare-const x86_bsp_guard (_ BitVec 64))
(declare-const x86_ap_guard (_ BitVec 64))

(assert (bvult x86_idx #x0000000000001000))
(assert (= (bvand x86_rx_start  #x0000000000000fff) #x0000000000000000))
(assert (= (bvand x86_rx_end    #x0000000000000fff) #x0000000000000000))
(assert (= (bvand x86_ro_start  #x0000000000000fff) #x0000000000000000))
(assert (= (bvand x86_ro_end    #x0000000000000fff) #x0000000000000000))
(assert (= (bvand x86_bsp_guard #x0000000000000fff) #x0000000000000000))
(assert (= (bvand x86_ap_guard  #x0000000000000fff) #x0000000000000000))
(assert (bvugt x86_rx_start #x0000000000008000))
(assert (bvult x86_rx_start x86_rx_end))
(assert (bvule x86_rx_end x86_ro_start))
(assert (bvult x86_ro_start x86_ro_end))
(assert (bvuge x86_bsp_guard x86_ro_end))
(assert (bvugt x86_ap_guard x86_bsp_guard))

(define-fun x86_pa () (_ BitVec 64) (bvshl x86_idx #x000000000000000c))
(define-fun x86_nx_bit () (_ BitVec 64) #x8000000000000000)

(define-fun x86_pte_post_smp () (_ BitVec 64)
  (ite (= x86_pa #x0000000000008000) (bvor #x0000000000008001 x86_nx_bit)
  (ite (= x86_pa #x0000000000000000) #x0000000000000000
  (ite (= x86_pa x86_bsp_guard)      #x0000000000000000
  (ite (= x86_pa x86_ap_guard)       #x0000000000000000
  (ite (bvult x86_pa x86_rx_start)   (bvor (bvor x86_pa #x0000000000000003) x86_nx_bit)
  (ite (bvult x86_pa x86_rx_end)     (bvor x86_pa #x0000000000000001)
  (ite (bvult x86_pa x86_ro_start)   (bvor (bvor x86_pa #x0000000000000003) x86_nx_bit)
  (ite (bvult x86_pa x86_ro_end)     (bvor (bvor x86_pa #x0000000000000001) x86_nx_bit)
                                     (bvor (bvor x86_pa #x0000000000000003) x86_nx_bit))))))))))

(define-fun x86_present ( (pte (_ BitVec 64)) ) Bool (= ((_ extract 0 0) pte) #b1))
(define-fun x86_writable ( (pte (_ BitVec 64)) ) Bool
  (and (x86_present pte) (= ((_ extract 1 1) pte) #b1)))
(define-fun x86_executable ( (pte (_ BitVec 64)) ) Bool
  (and (x86_present pte) (= ((_ extract 63 63) pte) #b0)))

(assert (not (and
  (= ((_ extract 0 0) arm_sctlr_el2) #b1)
  (= ((_ extract 2 2) arm_sctlr_el2) #b1)
  (= ((_ extract 3 3) arm_sctlr_el2) #b1)
  (= ((_ extract 12 12) arm_sctlr_el2) #b1)
  (= ((_ extract 19 19) arm_sctlr_el2) #b1)
  (not (and (arm_writable arm_l3_pte) (arm_executable arm_l3_pte)))
  (not (arm_executable arm_l2_mmio_pte))
  (not (arm_executable arm_l2_dram_pte))
  (=> (or (= arm_pa arm_bsp_guard) (= arm_pa arm_ap_guard))
      (not (arm_valid arm_l3_pte)))
  (not (and (x86_writable x86_pte_post_smp) (x86_executable x86_pte_post_smp)))
  (=> (or (= x86_pa #x0000000000000000) (= x86_pa x86_bsp_guard) (= x86_pa x86_ap_guard))
      (not (x86_present x86_pte_post_smp)))
)))
(check-sat)
