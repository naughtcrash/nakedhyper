; Auto-generated from disassembled el2_boot.o:
;   <nh_arm64_sync_code_range>, <_el2_ap_entry>, <nh_arm64_current_el>,
;   <nh_arm64_spin_lock>, <nh_arm64_spin_unlock>, <nh_arm64_atomic_load_64>, <nh_arm64_atomic_store_64>
(set-logic QF_BV)

(declare-const start_pa (_ BitVec 64))
(declare-const byte_len (_ BitVec 64))
(declare-const target_byte (_ BitVec 64))

(assert (bvuge byte_len #x0000000000000001))
(assert (bvule byte_len #x0000000000200000))
(assert (bvule start_pa #x0000ffffffff0000))
(assert (bvuge target_byte start_pa))
(assert (bvult target_byte (bvadd start_pa byte_len)))

(define-fun end_pa () (_ BitVec 64) (bvadd start_pa byte_len))
(define-fun aligned_start () (_ BitVec 64) (bvand start_pa #xffffffffffffffc0))
(define-fun target_line () (_ BitVec 64) (bvand target_byte #xffffffffffffffc0))

(declare-const ap_stacks_base (_ BitVec 64))
(declare-const core_a (_ BitVec 64))
(declare-const core_b (_ BitVec 64))
(assert (= (bvand ap_stacks_base #x0000000000000fff) #x0000000000000000))
(assert (bvuge ap_stacks_base #x0000000040010000))
(assert (bvule ap_stacks_base #x000000007f000000))

(define-fun ap_valid ( (cid (_ BitVec 64)) ) Bool
  (and (not (bvult cid #x0000000000000001))
       (not (bvugt cid #x000000000000000f))))

(define-fun ap_sp ( (cid (_ BitVec 64)) ) (_ BitVec 64)
  (bvand (bvadd ap_stacks_base (bvshl cid #x000000000000000f)) #xfffffffffffffff0))

(declare-const raw_current_el (_ BitVec 64))
(define-fun extracted_el () (_ BitVec 64)
  (bvand (bvlshr raw_current_el #x0000000000000002) #x0000000000000003))


(assert (not (and
  (bvule aligned_start target_line)
  (bvult target_line end_pa)
  (= (bvand (bvsub target_line aligned_start) #x000000000000003f) #x0000000000000000)
  (bvule (bvlshr (bvsub end_pa aligned_start) #x0000000000000006) #x0000000000008001)
  (not (ap_valid #x0000000000000000))
  (not (ap_valid #x0000000000000010))
  (=> (ap_valid core_a)
      (and (= (bvand (ap_sp core_a) #x000000000000000f) #x0000000000000000)
           (bvuge (ap_sp core_a) (bvadd ap_stacks_base #x0000000000008000))
           (bvule (ap_sp core_a) (bvadd ap_stacks_base #x0000000000078000))))
  (=> (and (ap_valid core_a) (ap_valid core_b) (not (= core_a core_b)))
      (or (bvuge (bvsub (ap_sp core_a) (ap_sp core_b)) #x0000000000008000)
          (bvuge (bvsub (ap_sp core_b) (ap_sp core_a)) #x0000000000008000)))
  (bvule extracted_el #x0000000000000003)
  (= ((_ extract 1 0) extracted_el) ((_ extract 3 2) raw_current_el))
)))
(check-sat)
