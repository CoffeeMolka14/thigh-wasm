(module
  ;; 16 pages = 1 MB linear memory (SoA layout, 4096-byte aligned arrays)
  ;; --- SKIN (N = 896, 16x28 per thigh) ---
  ;; 0x0000 (0)     : s_pos_x      0x6000 (24576) : s_rest_x
  ;; 0x1000 (4096)  : s_pos_y      0x7000 (28672) : s_rest_y
  ;; 0x2000 (8192)  : s_pos_z      0x8000 (32768) : s_inv_mass (-1=border pin, 0=femur bone, >0=flesh)
  ;; 0x3000 (12288) : s_old_x      0x9000 (36864) : s_stiff_home
  ;; 0x4000 (16384) : s_old_y      0xA000 (40960) : s_z_scratch
  ;; 0x5000 (20480) : s_old_z      0xB000 (45056) : s_flush
  ;; --- STOCKING (M = 768, 16x24 per thigh) ---
  ;; 0xC000  (49152): c_pos_x      0x12000 (73728): c_inv_mass
  ;; 0xD000  (53248): c_pos_y      0x13000 (77824): c_u_param
  ;; 0xE000  (57344): c_pos_z      0x14000 (81920): c_stretch
  ;; 0xF000  (61440): c_old_x      0x15000 (86016): c_bunch
  ;; 0x10000 (65536): c_old_y      0x16000 (90112): c_tear
  ;; 0x11000 (69632): c_old_z      0x17000 (94208): c_run
  ;; 0x18000 (98304): c_pinch_mask (0..1 pull-away release from leg wrap)
  ;; --- IO & CONSTRAINTS ---
  ;; 0x19000 (102400): touches[4] (64B stride)
  ;; 0x1A000 (106496): config block (24 x 4B)
  ;; 0x20000 (131072): skin_constraints[] (16B each)
  ;; 0x40000 (262144): stock_constraints[] (24B each)
  (memory (export "memory") 16)

  ;; -------------------------------------------------------------------------
  ;; 1. SIMD128 Skin Verlet: Rigid Femur Bone Core + Hyperelastic Viscoelastic Flesh
  ;; -------------------------------------------------------------------------
  (func $verlet_skin_simd
    (local $off i32)
    (local $n_bytes i32)
    (local $damp_v v128)
    (local $grav_v v128)
    (local $z_stiff_v v128)
    (local $z_damp_v v128)
    (local $zero_v v128)
    (local $one_v v128)
    (local $nl_xy v128)
    (local $k_cap v128)
    (local $nl_z v128)
    (local $vmax_xy v128)
    (local $vmin_xy v128)
    (local $vmax_z v128)
    (local $vmin_z v128)
    (local $z_lo v128)
    (local $z_hi v128)
    (local $f_dec v128)
    (local $f_thr v128)
    (local $f_gain v128)
    (local $im v128)
    (local $im_pos v128)
    (local $xy_mask v128)
    (local $z_mask v128)
    (local $sh v128)
    (local $px v128)
    (local $py v128)
    (local $pz v128)
    (local $ox v128)
    (local $oy v128)
    (local $oz v128)
    (local $dx v128)
    (local $dy v128)
    (local $d2 v128)
    (local $knl v128)
    (local $kz v128)
    (local $v v128)
    (local $f v128)
    (local $np v128)
    (local $fl v128)

    (local.set $n_bytes   (i32.shl (i32.load (i32.const 106496)) (i32.const 2)))
    (local.set $damp_v    (f32x4.splat (f32.load (i32.const 106508))))
    (local.set $grav_v    (f32x4.splat (f32.load (i32.const 106512))))
    (local.set $z_stiff_v (f32x4.splat (f32.load (i32.const 106516))))
    (local.set $z_damp_v  (f32x4.splat (f32.load (i32.const 106520))))
    (local.set $zero_v    (f32x4.splat (f32.const 0.0)))
    (local.set $one_v     (f32x4.splat (f32.const 1.0)))
    (local.set $nl_xy     (f32x4.splat (f32.const 68.0)))
    (local.set $k_cap     (f32x4.splat (f32.const 0.45)))
    (local.set $nl_z      (f32x4.splat (f32.const 4.2)))
    (local.set $vmax_xy   (f32x4.splat (f32.const 0.048)))
    (local.set $vmin_xy   (f32x4.splat (f32.const -0.048)))
    (local.set $vmax_z    (f32x4.splat (f32.const 0.095)))
    (local.set $vmin_z    (f32x4.splat (f32.const -0.095)))
    (local.set $z_lo      (f32x4.splat (f32.const -0.52)))
    (local.set $z_hi      (f32x4.splat (f32.const 0.44)))
    (local.set $f_dec     (f32x4.splat (f32.const 0.985)))
    (local.set $f_thr     (f32x4.splat (f32.const 0.14)))
    (local.set $f_gain    (f32x4.splat (f32.const 0.040)))
    (local.set $off       (i32.const 0))

    (block $done
      (loop $next
        (br_if $done (i32.ge_u (local.get $off) (local.get $n_bytes)))

        (local.set $im      (v128.load offset=32768 (local.get $off)))
        (local.set $im_pos  (f32x4.max (local.get $im) (local.get $zero_v)))
        ;; Bone (im == 0) & border (im < 0) are locked in XY; Z still cushions over bone!
        (local.set $xy_mask (f32x4.gt (local.get $im) (local.get $zero_v)))
        (local.set $z_mask  (f32x4.ge (local.get $im) (local.get $zero_v)))
        (local.set $sh      (v128.load offset=36864 (local.get $off)))

        (local.set $px (v128.load offset=0     (local.get $off)))
        (local.set $py (v128.load offset=4096  (local.get $off)))
        (local.set $ox (v128.load offset=12288 (local.get $off)))
        (local.set $oy (v128.load offset=16384 (local.get $off)))

        (local.set $dx  (f32x4.sub (v128.load offset=24576 (local.get $off)) (local.get $px)))
        (local.set $dy  (f32x4.sub (v128.load offset=28672 (local.get $off)) (local.get $py)))
        (local.set $d2  (f32x4.add (f32x4.mul (local.get $dx) (local.get $dx))
                                   (f32x4.mul (local.get $dy) (local.get $dy))))
        (local.set $knl
          (f32x4.min (local.get $k_cap)
            (f32x4.mul (local.get $sh)
              (f32x4.add (local.get $one_v) (f32x4.mul (local.get $d2) (local.get $nl_xy))))))

        ;; X
        (local.set $v (f32x4.mul (f32x4.sub (local.get $px) (local.get $ox)) (local.get $damp_v)))
        (local.set $v (f32x4.min (local.get $vmax_xy) (f32x4.max (local.get $vmin_xy) (local.get $v))))
        (v128.store offset=12288 (local.get $off) (local.get $px))
        (local.set $f (f32x4.mul (local.get $dx) (local.get $knl)))
        (local.set $np (f32x4.add (local.get $px) (v128.and (f32x4.add (local.get $v) (f32x4.mul (local.get $f) (local.get $im_pos))) (local.get $xy_mask))))
        (v128.store offset=0 (local.get $off) (local.get $np))

        ;; Y
        (local.set $v (f32x4.mul (f32x4.sub (local.get $py) (local.get $oy)) (local.get $damp_v)))
        (local.set $v (f32x4.min (local.get $vmax_xy) (f32x4.max (local.get $vmin_xy) (local.get $v))))
        (v128.store offset=16384 (local.get $off) (local.get $py))
        (local.set $f (f32x4.add (f32x4.mul (local.get $dy) (local.get $knl)) (local.get $grav_v)))
        (local.set $np (f32x4.add (local.get $py) (v128.and (f32x4.add (local.get $v) (f32x4.mul (local.get $f) (local.get $im_pos))) (local.get $xy_mask))))
        (v128.store offset=4096 (local.get $off) (local.get $np))

        ;; Z depth (nonlinear muscle/bone stop)
        (local.set $pz (v128.load offset=8192  (local.get $off)))
        (local.set $oz (v128.load offset=20480 (local.get $off)))
        (local.set $v  (f32x4.mul (f32x4.sub (local.get $pz) (local.get $oz)) (local.get $z_damp_v)))
        (local.set $v  (f32x4.min (local.get $vmax_z) (f32x4.max (local.get $vmin_z) (local.get $v))))
        (v128.store offset=20480 (local.get $off) (local.get $pz))
        (local.set $kz
          (f32x4.min (local.get $k_cap)
            (f32x4.mul (local.get $z_stiff_v)
              (f32x4.add (local.get $one_v) (f32x4.mul (f32x4.mul (local.get $pz) (local.get $pz)) (local.get $nl_z))))))
        (local.set $f  (f32x4.mul (f32x4.neg (local.get $pz)) (local.get $kz)))
        (local.set $np (f32x4.add (local.get $pz) (v128.and (f32x4.add (local.get $v) (local.get $f)) (local.get $z_mask))))
        (local.set $np (f32x4.min (local.get $z_hi) (f32x4.max (local.get $z_lo) (local.get $np))))
        (v128.store offset=8192 (local.get $off) (local.get $np))

        ;; Subtle pressure warmth
        (local.set $fl (f32x4.mul (v128.load offset=45056 (local.get $off)) (local.get $f_dec)))
        (local.set $fl (f32x4.add (local.get $fl)
          (f32x4.mul (f32x4.max (local.get $zero_v) (f32x4.sub (f32x4.neg (local.get $np)) (local.get $f_thr))) (local.get $f_gain))))
        (v128.store offset=45056 (local.get $off) (f32x4.min (local.get $one_v) (local.get $fl)))

        (local.set $off (i32.add (local.get $off) (i32.const 16)))
        (br $next)
      )
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 2. SIMD128 Stocking Verlet + Pinch Mask / Stretch / Bunch Decay
  ;; -------------------------------------------------------------------------
  (func $verlet_stocking_simd
    (local $off i32)
    (local $n_bytes i32)
    (local $damp_xy v128)
    (local $damp_z v128)
    (local $zero_v v128)
    (local $vmax v128)
    (local $vmin v128)
    (local $s_dec v128)
    (local $b_dec v128)
    (local $m_dec v128)
    (local $im v128)
    (local $mask v128)
    (local $p v128)
    (local $o v128)
    (local $v v128)

    (local.set $n_bytes (i32.shl (i32.load (i32.const 106536)) (i32.const 2)))
    (local.set $damp_xy (f32x4.splat (f32.load (i32.const 106552))))
    (local.set $damp_z  (f32x4.splat (f32.const 0.78)))
    (local.set $zero_v  (f32x4.splat (f32.const 0.0)))
    (local.set $vmax    (f32x4.splat (f32.const 0.08)))
    (local.set $vmin    (f32x4.splat (f32.const -0.08)))
    (local.set $s_dec   (f32x4.splat (f32.const 0.65)))
    (local.set $b_dec   (f32x4.splat (f32.const 0.80)))
    ;; Pinch mask decays smoothly when finger releases -> snappy elastic recoil back onto leg!
    (local.set $m_dec   (f32x4.splat (f32.const 0.82)))
    (local.set $off     (i32.const 0))

    (block $done
      (loop $next
        (br_if $done (i32.ge_u (local.get $off) (local.get $n_bytes)))

        (local.set $im   (v128.load offset=73728 (local.get $off)))
        (local.set $mask (f32x4.gt (local.get $im) (local.get $zero_v)))

        ;; X
        (local.set $p (v128.load offset=49152 (local.get $off)))
        (local.set $o (v128.load offset=61440 (local.get $off)))
        (local.set $v (f32x4.mul (f32x4.sub (local.get $p) (local.get $o)) (local.get $damp_xy)))
        (local.set $v (f32x4.min (local.get $vmax) (f32x4.max (local.get $vmin) (local.get $v))))
        (v128.store offset=61440 (local.get $off) (local.get $p))
        (v128.store offset=49152 (local.get $off) (f32x4.add (local.get $p) (v128.and (local.get $v) (local.get $mask))))

        ;; Y
        (local.set $p (v128.load offset=53248 (local.get $off)))
        (local.set $o (v128.load offset=65536 (local.get $off)))
        (local.set $v (f32x4.mul (f32x4.sub (local.get $p) (local.get $o)) (local.get $damp_xy)))
        (local.set $v (f32x4.min (local.get $vmax) (f32x4.max (local.get $vmin) (local.get $v))))
        (v128.store offset=65536 (local.get $off) (local.get $p))
        (v128.store offset=53248 (local.get $off) (f32x4.add (local.get $p) (v128.and (local.get $v) (local.get $mask))))

        ;; Z
        (local.set $p (v128.load offset=57344 (local.get $off)))
        (local.set $o (v128.load offset=69632 (local.get $off)))
        (local.set $v (f32x4.mul (f32x4.sub (local.get $p) (local.get $o)) (local.get $damp_z)))
        (local.set $v (f32x4.min (local.get $vmax) (f32x4.max (local.get $vmin) (local.get $v))))
        (v128.store offset=69632 (local.get $off) (local.get $p))
        (v128.store offset=57344 (local.get $off) (f32x4.add (local.get $p) (v128.and (local.get $v) (local.get $mask))))

        (v128.store offset=81920 (local.get $off) (f32x4.mul (v128.load offset=81920 (local.get $off)) (local.get $s_dec)))
        (v128.store offset=86016 (local.get $off) (f32x4.mul (v128.load offset=86016 (local.get $off)) (local.get $b_dec)))
        (v128.store offset=98304 (local.get $off) (f32x4.mul (v128.load offset=98304 (local.get $off)) (local.get $m_dec)))

        (local.set $off (i32.add (local.get $off) (i32.const 16)))
        (br $next)
      )
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 3. Multi-Touch: Mode 0 = Press Flesh (SIMD), Mode 1 = Persistent Pinch / Pull-Away / Fold
  ;; -------------------------------------------------------------------------
  (func $apply_touches
    (local $t i32)
    (local $t_ptr i32)
    (local $mode f32)
    (local $off i32)
    (local $n_bytes i32)
    (local $c_n i32)
    (local $st_cols i32)
    (local $st_rows i32)
    (local $st_thigh_n i32)
    (local $tx f32)
    (local $ty f32)
    (local $dx f32)
    (local $dy f32)
    (local $rad f32)
    (local $str f32)
    (local $grab_idx i32)
    (local $slide_r f32)
    ;; Pinch cluster vars
    (local $g_thigh i32)
    (local $g_rem i32)
    (local $gr i32)
    (local $gc i32)
    (local $g_base i32)
    (local $r i32)
    (local $c i32)
    (local $idx i32)
    (local $dr_f f32)
    (local $dc_f f32)
    (local $gdist f32)
    (local $adr f32)
    (local $im_s f32)
    (local $tear_s f32)
    (local $w f32)
    (local $w_free f32)
    (local $tpx f32)
    (local $tpy f32)
    (local $cur_x f32)
    (local $cur_y f32)
    (local $dy_c f32)
    ;; SIMD press vars
    (local $tx_v v128)
    (local $ty_v v128)
    (local $dx_v v128)
    (local $dy_v v128)
    (local $inv_rad_v v128)
    (local $str_v v128)
    (local $zero_v v128)
    (local $one_v v128)
    (local $eps_v v128)
    (local $bone_z_min v128)
    (local $drag_k v128)
    (local $push_k v128)
    (local $poke_k v128)
    (local $ring_c v128)
    (local $ring_iw v128)
    (local $ring_k v128)
    (local $roll_k v128)
    (local $px v128)
    (local $py v128)
    (local $pz v128)
    (local $im v128)
    (local $im_xy v128)
    (local $im_z v128)
    (local $rx_v v128)
    (local $ry_v v128)
    (local $dist v128)
    (local $u v128)
    (local $t1_v v128)
    (local $w_v v128)
    (local $w_xy v128)
    (local $w_z v128)
    (local $push v128)
    (local $rt v128)
    (local $fwd v128)

    (local.set $n_bytes    (i32.shl (i32.load (i32.const 106496)) (i32.const 2)))
    (local.set $c_n        (i32.load (i32.const 106536)))
    (local.set $st_cols    (i32.load (i32.const 106544)))
    (local.set $st_rows    (i32.load (i32.const 106548)))
    (local.set $st_thigh_n (i32.mul (local.get $st_cols) (local.get $st_rows)))

    (local.set $zero_v     (f32x4.splat (f32.const 0.0)))
    (local.set $one_v      (f32x4.splat (f32.const 1.0)))
    (local.set $eps_v      (f32x4.splat (f32.const 0.0001)))
    (local.set $bone_z_min (f32x4.splat (f32.const 0.28)))
    (local.set $drag_k     (f32x4.splat (f32.const 0.65)))
    (local.set $push_k     (f32x4.splat (f32.const 0.022)))
    (local.set $poke_k     (f32x4.splat (f32.const 0.072)))
    (local.set $ring_c     (f32x4.splat (f32.const 1.06)))
    (local.set $ring_iw    (f32x4.splat (f32.const 1.55)))
    (local.set $ring_k     (f32x4.splat (f32.const 0.026)))
    (local.set $roll_k     (f32x4.splat (f32.const 0.42)))

    (local.set $t (i32.const 0))
    (block $t_done
      (loop $t_loop
        (br_if $t_done (i32.ge_u (local.get $t) (i32.const 4)))
        (local.set $t_ptr (i32.add (i32.const 102400) (i32.shl (local.get $t) (i32.const 6))))

        (if (f32.gt (f32.load offset=0 (local.get $t_ptr)) (f32.const 0.5))
          (then
            (local.set $tx       (f32.load offset=4  (local.get $t_ptr)))
            (local.set $ty       (f32.load offset=8  (local.get $t_ptr)))
            (local.set $dx       (f32.load offset=12 (local.get $t_ptr)))
            (local.set $dy       (f32.load offset=16 (local.get $t_ptr)))
            (local.set $rad      (f32.load offset=20 (local.get $t_ptr)))
            (local.set $mode     (f32.load offset=24 (local.get $t_ptr)))
            (local.set $grab_idx (i32.load offset=28 (local.get $t_ptr)))
            (local.set $slide_r  (f32.load offset=32 (local.get $t_ptr)))
            (local.set $str      (f32.load offset=36 (local.get $t_ptr)))

            (if (f32.lt (local.get $mode) (f32.const 0.5))
              (then
                ;; === MODE 0: PRESS / SQUISH SOFT TISSUE AGAINST RIGID FEMUR ===
                (local.set $tx_v      (f32x4.splat (local.get $tx)))
                (local.set $ty_v      (f32x4.splat (local.get $ty)))
                (local.set $dx_v      (f32x4.splat (local.get $dx)))
                (local.set $dy_v      (f32x4.splat (local.get $dy)))
                (local.set $inv_rad_v (f32x4.splat (f32.div (f32.const 1.0) (local.get $rad))))
                (local.set $str_v     (f32x4.splat (local.get $str)))

                (local.set $off (i32.const 0))
                (block $v_done
                  (loop $v_loop
                    (br_if $v_done (i32.ge_u (local.get $off) (local.get $n_bytes)))

                    (local.set $im    (v128.load offset=32768 (local.get $off)))
                    (local.set $im_xy (f32x4.max (local.get $im) (local.get $zero_v)))
                    (local.set $im_z  (v128.and (f32x4.max (local.get $im) (local.get $bone_z_min))
                                                (f32x4.ge (local.get $im) (local.get $zero_v))))

                    (local.set $px (v128.load offset=0    (local.get $off)))
                    (local.set $py (v128.load offset=4096 (local.get $off)))
                    (local.set $pz (v128.load offset=8192 (local.get $off)))

                    (local.set $rx_v (f32x4.sub (local.get $px) (local.get $tx_v)))
                    (local.set $ry_v (f32x4.sub (local.get $py) (local.get $ty_v)))
                    (local.set $dist
                      (f32x4.sqrt
                        (f32x4.add
                          (f32x4.add (f32x4.mul (local.get $rx_v) (local.get $rx_v))
                                     (f32x4.mul (local.get $ry_v) (local.get $ry_v)))
                          (local.get $eps_v))))
                    (local.set $u    (f32x4.mul (local.get $dist) (local.get $inv_rad_v)))
                    (local.set $t1_v (f32x4.max (local.get $zero_v) (f32x4.sub (local.get $one_v) (local.get $u))))
                    (local.set $w_v  (f32x4.mul (local.get $t1_v) (local.get $t1_v)))
                    (local.set $w_xy (f32x4.mul (local.get $w_v) (local.get $im_xy)))
                    (local.set $w_z  (f32x4.mul (local.get $w_v) (local.get $im_z)))

                    (local.set $push
                      (f32x4.div
                        (f32x4.mul (f32x4.mul (local.get $w_xy) (local.get $t1_v))
                                   (f32x4.mul (local.get $push_k) (local.get $str_v)))
                        (local.get $dist)))

                    (local.set $px
                      (f32x4.add
                        (f32x4.add (local.get $px) (f32x4.mul (local.get $dx_v) (f32x4.mul (local.get $w_xy) (local.get $drag_k))))
                        (f32x4.mul (local.get $rx_v) (local.get $push))))
                    (local.set $py
                      (f32x4.add
                        (f32x4.add (local.get $py) (f32x4.mul (local.get $dy_v) (f32x4.mul (local.get $w_xy) (local.get $drag_k))))
                        (f32x4.mul (local.get $ry_v) (local.get $push))))

                    (local.set $pz
                      (f32x4.sub (local.get $pz)
                                 (f32x4.mul (local.get $w_z) (f32x4.mul (local.get $poke_k) (local.get $str_v)))))

                    (local.set $rt
                      (f32x4.max (local.get $zero_v)
                        (f32x4.sub (local.get $one_v)
                          (f32x4.mul (f32x4.abs (f32x4.sub (local.get $u) (local.get $ring_c)))
                                     (local.get $ring_iw)))))
                    (local.set $fwd
                      (f32x4.max (local.get $zero_v)
                        (f32x4.div
                          (f32x4.add (f32x4.mul (local.get $rx_v) (local.get $dx_v))
                                     (f32x4.mul (local.get $ry_v) (local.get $dy_v)))
                          (local.get $dist))))
                    (local.set $pz
                      (f32x4.add (local.get $pz)
                        (f32x4.mul (f32x4.mul (f32x4.mul (local.get $rt) (local.get $rt)) (local.get $im_z))
                                   (f32x4.add (f32x4.mul (local.get $ring_k) (local.get $str_v))
                                              (f32x4.mul (local.get $fwd) (local.get $roll_k))))))

                    (v128.store offset=0    (local.get $off) (local.get $px))
                    (v128.store offset=4096 (local.get $off) (local.get $py))
                    (v128.store offset=8192 (local.get $off) (local.get $pz))

                    (local.set $off (i32.add (local.get $off) (i32.const 16)))
                    (br $v_loop)
                  )
                )
              )
              (else
                ;; === MODE 1: PERSISTENT PINCH (PULL FAR OFF LEG OR SLIDE INTO FOLDS) ===
                (if (i32.and (i32.ge_s (local.get $grab_idx) (i32.const 0))
                             (i32.lt_s (local.get $grab_idx) (local.get $c_n)))
                  (then
                    (local.set $g_thigh (i32.div_u (local.get $grab_idx) (local.get $st_thigh_n)))
                    (local.set $g_rem   (i32.rem_u (local.get $grab_idx) (local.get $st_thigh_n)))
                    (local.set $gr      (i32.div_u (local.get $g_rem) (local.get $st_cols)))
                    (local.set $gc      (i32.rem_u (local.get $g_rem) (local.get $st_cols)))
                    (local.set $g_base  (i32.mul (local.get $g_thigh) (local.get $st_thigh_n)))
                    (local.set $dy_c    (f32.min (f32.const 0.085) (f32.max (f32.const -0.085) (local.get $dy))))

                    (local.set $r (i32.const 0))
                    (block $pr_done
                      (loop $pr_loop
                        (br_if $pr_done (i32.ge_u (local.get $r) (local.get $st_rows)))
                        (local.set $dr_f (f32.convert_i32_s (i32.sub (local.get $r) (local.get $gr))))
                        (local.set $adr  (f32.abs (local.get $dr_f)))

                        (local.set $c (i32.const 0))
                        (block $pc_done
                          (loop $pc_loop
                            (br_if $pc_done (i32.ge_u (local.get $c) (local.get $st_cols)))
                            (local.set $idx (i32.add (local.get $g_base) (i32.add (i32.mul (local.get $r) (local.get $st_cols)) (local.get $c))))
                            (local.set $off (i32.shl (local.get $idx) (i32.const 2)))
                            (local.set $im_s (f32.load offset=73728 (local.get $off)))

                            (if (f32.gt (local.get $im_s) (f32.const 0.0))
                              (then
                                (local.set $dc_f  (f32.convert_i32_s (i32.sub (local.get $c) (local.get $gc))))
                                (local.set $gdist (f32.sqrt (f32.add (f32.mul (local.get $dr_f) (local.get $dr_f))
                                                                     (f32.mul (local.get $dc_f) (local.get $dc_f)))))
                                (local.set $tear_s (f32.load offset=90112 (local.get $off)))

                                (if (f32.lt (local.get $slide_r) (f32.const 0.58))
                                  (then
                                    ;; --- PULL AWAY / ELASTIC TENT STRETCH ---
                                    ;; Release a generous region from skin wrap so nylon pulls cleanly off the leg!
                                    (if (f32.lt (local.get $gdist) (f32.const 6.2))
                                      (then
                                        (local.set $w_free (f32.min (f32.const 1.0) (f32.mul (f32.sub (f32.const 1.0) (f32.div (local.get $gdist) (f32.const 6.2))) (f32.const 1.55))))
                                        (f32.store offset=98304 (local.get $off)
                                          (f32.max (f32.load offset=98304 (local.get $off)) (local.get $w_free)))
                                      )
                                    )
                                    ;; Direct fingertip grip follows finger anywhere on screen!
                                    (if (f32.lt (local.get $gdist) (f32.const 2.6))
                                      (then
                                        (local.set $w (f32.sub (f32.const 1.0) (f32.div (local.get $gdist) (f32.const 2.6))))
                                        (local.set $w (f32.mul (f32.mul (local.get $w) (local.get $w))
                                                               (f32.max (f32.const 0.08) (f32.sub (f32.const 1.0) (f32.mul (local.get $tear_s) (f32.const 0.92))))))
                                        (local.set $tpx (f32.add (local.get $tx) (f32.mul (local.get $dc_f) (f32.const 0.025))))
                                        (local.set $tpy (f32.sub (local.get $ty) (f32.mul (local.get $dr_f) (f32.const 0.032))))
                                        (local.set $cur_x (f32.load offset=49152 (local.get $off)))
                                        (local.set $cur_y (f32.load offset=53248 (local.get $off)))

                                        (f32.store offset=49152 (local.get $off)
                                          (f32.add (local.get $cur_x) (f32.mul (f32.sub (local.get $tpx) (local.get $cur_x)) (f32.mul (local.get $w) (f32.const 0.78)))))
                                        (f32.store offset=53248 (local.get $off)
                                          (f32.add (local.get $cur_y) (f32.mul (f32.sub (local.get $tpy) (local.get $cur_y)) (f32.mul (local.get $w) (f32.const 0.78)))))
                                        (f32.store offset=57344 (local.get $off)
                                          (f32.max (f32.load offset=57344 (local.get $off)) (f32.mul (local.get $w) (f32.const 0.30))))
                                      )
                                    )
                                  )
                                  (else
                                    ;; --- VERTICAL SLIDE DOWN INTO ACCORDION FOLDS / UP TO SMOOTH ---
                                    (if (f32.lt (local.get $adr) (f32.const 4.0))
                                      (then
                                        (local.set $w (f32.sub (f32.const 1.0) (f32.div (local.get $adr) (f32.const 4.0))))
                                        (local.set $w (f32.mul (local.get $w)
                                                               (f32.add (f32.const 0.72)
                                                                        (f32.mul (f32.const 0.28)
                                                                                 (f32.max (f32.const 0.0) (f32.sub (f32.const 1.0) (f32.div (f32.abs (local.get $dc_f)) (f32.const 10.0))))))))
                                        (f32.store offset=53248 (local.get $off)
                                          (f32.add (f32.load offset=53248 (local.get $off)) (f32.mul (local.get $dy_c) (f32.mul (local.get $w) (f32.const 1.25)))))
                                        (f32.store offset=98304 (local.get $off)
                                          (f32.max (f32.load offset=98304 (local.get $off)) (f32.mul (local.get $w) (f32.const 0.18))))
                                      )
                                    )
                                  )
                                )
                              )
                            )
                            (local.set $c (i32.add (local.get $c) (i32.const 1)))
                            (br $pc_loop)
                          )
                        )
                        (local.set $r (i32.add (local.get $r) (i32.const 1)))
                        (br $pr_loop)
                      )
                    )
                  )
                )
              )
            )
          )
        )
        (local.set $t (i32.add (local.get $t) (i32.const 1)))
        (br $t_loop)
      )
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 4. Skin PBD Constraints (anchored firmly to rigid femur bone)
  ;; -------------------------------------------------------------------------
  (func $solve_skin_constraints (param $iter i32)
    (local $c i32)
    (local $c_count i32)
    (local $c_ptr i32)
    (local $vol_gain f32)
    (local $a_off i32)
    (local $b_off i32)
    (local $wa f32)
    (local $wb f32)
    (local $wsum f32)
    (local $rest f32)
    (local $stiff f32)
    (local $ax f32)
    (local $ay f32)
    (local $bx f32)
    (local $by f32)
    (local $dx f32)
    (local $dy f32)
    (local $dist f32)
    (local $corr f32)
    (local $ca f32)
    (local $cb f32)
    (local $strain f32)
    (local $dz f32)

    (local.set $c_count  (i32.load (i32.const 106500)))
    (local.set $vol_gain (f32.load (i32.const 106524)))
    (local.set $c        (i32.const 0))
    (local.set $c_ptr    (i32.const 131072))

    (block $done
      (loop $next
        (br_if $done (i32.ge_u (local.get $c) (local.get $c_count)))

        (local.set $a_off (i32.shl (i32.load offset=0 (local.get $c_ptr)) (i32.const 2)))
        (local.set $b_off (i32.shl (i32.load offset=4 (local.get $c_ptr)) (i32.const 2)))
        (local.set $wa    (f32.max (f32.const 0.0) (f32.load offset=32768 (local.get $a_off))))
        (local.set $wb    (f32.max (f32.const 0.0) (f32.load offset=32768 (local.get $b_off))))
        (local.set $wsum  (f32.add (local.get $wa) (local.get $wb)))

        (if (f32.gt (local.get $wsum) (f32.const 0.0))
          (then
            (local.set $rest  (f32.load offset=8  (local.get $c_ptr)))
            (local.set $stiff (f32.load offset=12 (local.get $c_ptr)))
            (local.set $ax    (f32.load offset=0    (local.get $a_off)))
            (local.set $ay    (f32.load offset=4096 (local.get $a_off)))
            (local.set $bx    (f32.load offset=0    (local.get $b_off)))
            (local.set $by    (f32.load offset=4096 (local.get $b_off)))

            (local.set $dx (f32.sub (local.get $bx) (local.get $ax)))
            (local.set $dy (f32.sub (local.get $by) (local.get $ay)))
            (local.set $dist
              (f32.sqrt
                (f32.add
                  (f32.add (f32.mul (local.get $dx) (local.get $dx))
                           (f32.mul (local.get $dy) (local.get $dy)))
                  (f32.const 0.000001))))

            (local.set $corr
              (f32.div
                (f32.mul (f32.div (f32.sub (local.get $dist) (local.get $rest)) (local.get $dist))
                         (local.get $stiff))
                (local.get $wsum)))

            (local.set $ca (f32.mul (local.get $corr) (local.get $wa)))
            (local.set $cb (f32.mul (local.get $corr) (local.get $wb)))

            (f32.store offset=0    (local.get $a_off) (f32.add (local.get $ax) (f32.mul (local.get $dx) (local.get $ca))))
            (f32.store offset=4096 (local.get $a_off) (f32.add (local.get $ay) (f32.mul (local.get $dy) (local.get $ca))))
            (f32.store offset=0    (local.get $b_off) (f32.sub (local.get $bx) (f32.mul (local.get $dx) (local.get $cb))))
            (f32.store offset=4096 (local.get $b_off) (f32.sub (local.get $by) (f32.mul (local.get $dy) (local.get $cb))))

            (if (i32.eqz (local.get $iter))
              (then
                (if (f32.gt (local.get $rest) (f32.const 0.001))
                  (then
                    (local.set $strain (f32.div (f32.sub (local.get $rest) (local.get $dist)) (local.get $rest)))
                    (local.set $strain (f32.min (f32.const 0.35) (f32.max (f32.const -0.35) (local.get $strain))))
                    (local.set $dz (f32.mul (f32.mul (local.get $strain) (local.get $vol_gain)) (f32.const 0.045)))
                    (f32.store offset=8192 (local.get $a_off)
                      (f32.add (f32.load offset=8192 (local.get $a_off)) (f32.mul (local.get $dz) (local.get $wa))))
                    (f32.store offset=8192 (local.get $b_off)
                      (f32.add (f32.load offset=8192 (local.get $b_off)) (f32.mul (local.get $dz) (local.get $wb))))
                  )
                )
              )
            )
          )
        )
        (local.set $c     (i32.add (local.get $c) (i32.const 1)))
        (local.set $c_ptr (i32.add (local.get $c_ptr) (i32.const 16)))
        (br $next)
      )
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 5. Soft Thigh-to-Thigh Midline Collision
  ;; -------------------------------------------------------------------------
  (func $solve_thigh_collision
    (local $cols i32)
    (local $rows i32)
    (local $thigh_n i32)
    (local $r i32)
    (local $lo i32)
    (local $ro i32)
    (local $lx f32)
    (local $rx f32)
    (local $pen f32)
    (local $half f32)
    (local $bulge f32)

    (local.set $cols    (i32.load (i32.const 106528)))
    (local.set $rows    (i32.load (i32.const 106532)))
    (local.set $thigh_n (i32.mul (local.get $cols) (local.get $rows)))
    (local.set $r       (i32.const 1))

    (block $done
      (loop $next
        (br_if $done (i32.ge_u (local.get $r) (i32.sub (local.get $rows) (i32.const 1))))

        (local.set $lo (i32.shl (i32.add (i32.mul (local.get $r) (local.get $cols)) (i32.sub (local.get $cols) (i32.const 1))) (i32.const 2)))
        (local.set $ro (i32.shl (i32.add (local.get $thigh_n) (i32.mul (local.get $r) (local.get $cols))) (i32.const 2)))

        (local.set $lx (f32.load offset=0 (local.get $lo)))
        (local.set $rx (f32.load offset=0 (local.get $ro)))
        (local.set $pen (f32.sub (local.get $lx) (f32.sub (local.get $rx) (f32.const 0.004))))

        (if (f32.gt (local.get $pen) (f32.const 0.0))
          (then
            (local.set $half  (f32.mul (local.get $pen) (f32.const 0.5)))
            (local.set $bulge (f32.min (f32.const 0.05) (f32.mul (local.get $pen) (f32.const 0.36))))
            (f32.store offset=0 (local.get $lo) (f32.sub (local.get $lx) (local.get $half)))
            (f32.store offset=0 (local.get $ro) (f32.add (local.get $rx) (local.get $half)))
            (f32.store offset=8192 (local.get $lo) (f32.add (f32.load offset=8192 (local.get $lo)) (local.get $bulge)))
            (f32.store offset=8192 (local.get $ro) (f32.add (f32.load offset=8192 (local.get $ro)) (local.get $bulge)))
          )
        )
        (local.set $r (i32.add (local.get $r) (i32.const 1)))
        (br $next)
      )
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 6. Stocking PBD: High-Elasticity Pull-Off, Accordion Folds & Organic Tear
  ;; -------------------------------------------------------------------------
  (func $solve_stocking_constraints (param $iter i32)
    (local $c i32)
    (local $c_count i32)
    (local $c_ptr i32)
    (local $st_cols i32)
    (local $st_thigh_n i32)
    (local $tear_en f32)
    (local $flags i32)
    (local $a i32)
    (local $b i32)
    (local $a_off i32)
    (local $b_off i32)
    (local $wa f32)
    (local $wb f32)
    (local $wsum f32)
    (local $rest f32)
    (local $stiff f32)
    (local $max_r f32)
    (local $ax f32)
    (local $ay f32)
    (local $az f32)
    (local $bx f32)
    (local $by f32)
    (local $bz f32)
    (local $dx f32)
    (local $dy f32)
    (local $dz f32)
    (local $dist f32)
    (local $ratio f32)
    (local $eff_max f32)
    (local $ta f32)
    (local $tb f32)
    (local $ra f32)
    (local $rb f32)
    (local $stiff_eff f32)
    (local $corr f32)
    (local $ca f32)
    (local $cb f32)
    (local $comp f32)
    (local $step_k i32)
    (local $nb i32)
    (local $nb_off i32)
    (local $base_lo i32)
    (local $base_hi i32)
    (local $run_val f32)
    (local $inv_gap f32)

    (local.set $c_count    (i32.load (i32.const 106540)))
    (local.set $st_cols    (i32.load (i32.const 106544)))
    (local.set $st_thigh_n (i32.mul (local.get $st_cols) (i32.load (i32.const 106548))))
    (local.set $tear_en    (f32.load (i32.const 106560)))
    (local.set $c          (i32.const 0))
    (local.set $c_ptr      (i32.const 262144))

    (block $done
      (loop $next
        (br_if $done (i32.ge_u (local.get $c) (local.get $c_count)))

        (local.set $flags (i32.load offset=20 (local.get $c_ptr)))
        (if (i32.and (local.get $flags) (i32.const 1))
          (then
            (local.set $a     (i32.load offset=0 (local.get $c_ptr)))
            (local.set $b     (i32.load offset=4 (local.get $c_ptr)))
            (local.set $a_off (i32.shl (local.get $a) (i32.const 2)))
            (local.set $b_off (i32.shl (local.get $b) (i32.const 2)))
            (local.set $wa    (f32.load offset=73728 (local.get $a_off)))
            (local.set $wb    (f32.load offset=73728 (local.get $b_off)))
            (local.set $wsum  (f32.add (local.get $wa) (local.get $wb)))

            (if (f32.gt (local.get $wsum) (f32.const 0.0))
              (then
                (local.set $rest  (f32.load offset=8  (local.get $c_ptr)))
                (local.set $stiff (f32.load offset=12 (local.get $c_ptr)))
                (local.set $max_r (f32.load offset=16 (local.get $c_ptr)))
                (local.set $ax    (f32.load offset=49152 (local.get $a_off)))
                (local.set $ay    (f32.load offset=53248 (local.get $a_off)))
                (local.set $az    (f32.load offset=57344 (local.get $a_off)))
                (local.set $bx    (f32.load offset=49152 (local.get $b_off)))
                (local.set $by    (f32.load offset=53248 (local.get $b_off)))
                (local.set $bz    (f32.load offset=57344 (local.get $b_off)))

                (local.set $dx (f32.sub (local.get $bx) (local.get $ax)))
                (local.set $dy (f32.sub (local.get $by) (local.get $ay)))
                (local.set $dz (f32.mul (f32.sub (local.get $bz) (local.get $az)) (f32.const 0.55)))
                (local.set $dist
                  (f32.sqrt
                    (f32.add
                      (f32.add (f32.add (f32.mul (local.get $dx) (local.get $dx))
                                        (f32.mul (local.get $dy) (local.get $dy)))
                               (f32.mul (local.get $dz) (local.get $dz)))
                      (f32.const 0.000001))))
                (local.set $ratio (f32.div (local.get $dist) (f32.max (local.get $rest) (f32.const 0.001))))

                (if (i32.eqz (local.get $iter))
                  (then
                    ;; Real-time stretch sheen metric
                    (if (f32.gt (local.get $ratio) (f32.const 1.05))
                      (then
                        (local.set $comp (f32.min (f32.const 2.0) (f32.sub (local.get $ratio) (f32.const 1.05))))
                        (f32.store offset=81920 (local.get $a_off) (f32.max (f32.load offset=81920 (local.get $a_off)) (local.get $comp)))
                        (f32.store offset=81920 (local.get $b_off) (f32.max (f32.load offset=81920 (local.get $b_off)) (local.get $comp)))
                      )
                    )
                    ;; Vertical accordion bunching
                    (if (i32.and (local.get $flags) (i32.const 8))
                      (then
                        (if (f32.lt (local.get $ratio) (f32.const 0.94))
                          (then
                            (local.set $comp (f32.min (f32.const 0.95) (f32.sub (f32.const 0.94) (local.get $ratio))))
                            (f32.store offset=86016 (local.get $a_off) (f32.max (f32.load offset=86016 (local.get $a_off)) (local.get $comp)))
                            (f32.store offset=86016 (local.get $b_off) (f32.max (f32.load offset=86016 (local.get $b_off)) (local.get $comp)))
                          )
                        )
                      )
                    )

                    ;; Tearing ONLY possible during active PINCH pull-away (never on Press/Jiggle/Slide)
                    (if (f32.gt (local.get $tear_en) (f32.const 0.5))
                      (then
                        (local.set $ta (f32.load offset=90112 (local.get $a_off)))
                        (local.set $tb (f32.load offset=90112 (local.get $b_off)))
                        (local.set $ra (f32.load offset=94208 (local.get $a_off)))
                        (local.set $rb (f32.load offset=94208 (local.get $b_off)))
                        (local.set $eff_max (local.get $max_r))
                        (if (f32.gt (f32.max (local.get $ra) (local.get $rb)) (f32.const 0.25))
                          (then (local.set $eff_max (f32.mul (local.get $eff_max) (f32.const 0.82))))
                        )
                        (if (f32.gt (local.get $ratio) (local.get $eff_max))
                          (then
                            (i32.store offset=20 (local.get $c_ptr) (i32.const 0))
                            (i32.store (i32.const 106564) (i32.add (i32.load (i32.const 106564)) (i32.const 1)))

                            ;; Smooth continuous tear field for organic per-pixel frayed hole
                            (f32.store offset=90112 (local.get $a_off) (f32.min (f32.const 1.0) (f32.add (local.get $ta) (f32.const 0.78))))
                            (f32.store offset=90112 (local.get $b_off) (f32.min (f32.const 1.0) (f32.add (local.get $tb) (f32.const 0.78))))

                            ;; Vertical topological ladder run ("strelka") along knit column
                            (if (i32.and (local.get $flags) (i32.const 2))
                              (then
                                (f32.store offset=94208 (local.get $a_off) (f32.const 1.0))
                                (f32.store offset=94208 (local.get $b_off) (f32.max (local.get $rb) (f32.const 0.65)))
                                (if (i32.lt_u (local.get $a) (local.get $st_thigh_n))
                                  (then
                                    (local.set $base_lo (i32.const 0))
                                    (local.set $base_hi (local.get $st_thigh_n))
                                  )
                                  (else
                                    (local.set $base_lo (local.get $st_thigh_n))
                                    (local.set $base_hi (i32.shl (local.get $st_thigh_n) (i32.const 1)))
                                  )
                                )
                                (local.set $run_val (f32.const 0.90))
                                (local.set $step_k (i32.const 1))
                                (block $lad_done
                                  (loop $lad_loop
                                    (br_if $lad_done (i32.gt_u (local.get $step_k) (i32.const 7)))
                                    (local.set $nb (i32.sub (local.get $a) (i32.mul (local.get $step_k) (local.get $st_cols))))
                                    (if (i32.ge_s (local.get $nb) (local.get $base_lo))
                                      (then
                                        (local.set $nb_off (i32.shl (local.get $nb) (i32.const 2)))
                                        (f32.store offset=94208 (local.get $nb_off)
                                          (f32.max (f32.load offset=94208 (local.get $nb_off)) (local.get $run_val)))
                                      )
                                    )
                                    (local.set $nb (i32.add (local.get $a) (i32.mul (local.get $step_k) (local.get $st_cols))))
                                    (if (i32.lt_s (local.get $nb) (local.get $base_hi))
                                      (then
                                        (local.set $nb_off (i32.shl (local.get $nb) (i32.const 2)))
                                        (f32.store offset=94208 (local.get $nb_off)
                                          (f32.max (f32.load offset=94208 (local.get $nb_off)) (local.get $run_val)))
                                      )
                                    )
                                    (local.set $run_val (f32.mul (local.get $run_val) (f32.const 0.80)))
                                    (local.set $step_k (i32.add (local.get $step_k) (i32.const 1)))
                                    (br $lad_loop)
                                  )
                                )
                              )
                            )
                            (local.set $flags (i32.const 0))
                          )
                        )
                      )
                    )
                  )
                )

                ;; Solve intact elastic nylon spring
                (if (i32.and (local.get $flags) (i32.const 1))
                  (then
                    (local.set $stiff_eff (local.get $stiff))
                    ;; Vertical warp collapses softly into folds when compressed
                    (if (i32.and (local.get $flags) (i32.const 8))
                      (then
                        (if (f32.lt (local.get $dist) (local.get $rest))
                          (then (local.set $stiff_eff (f32.const 0.022)))
                        )
                      )
                    )
                    ;; While stretching in pinch pull-off, let nylon stretch generously before reaching taut stop!
                    (if (f32.gt (f32.max (f32.load offset=98304 (local.get $a_off))
                                         (f32.load offset=98304 (local.get $b_off))) (f32.const 0.25))
                      (then (local.set $stiff_eff (f32.mul (local.get $stiff_eff) (f32.const 0.42))))
                    )

                    (local.set $corr
                      (f32.div
                        (f32.mul (f32.div (f32.sub (local.get $dist) (local.get $rest)) (local.get $dist))
                                 (local.get $stiff_eff))
                        (local.get $wsum)))
                    (local.set $ca (f32.mul (local.get $corr) (local.get $wa)))
                    (local.set $cb (f32.mul (local.get $corr) (local.get $wb)))

                    (local.set $ay (f32.add (local.get $ay) (f32.mul (local.get $dy) (local.get $ca))))
                    (local.set $by (f32.sub (local.get $by) (f32.mul (local.get $dy) (local.get $cb))))

                    (if (i32.and (local.get $flags) (i32.const 8))
                      (then
                        (local.set $inv_gap (f32.sub (f32.add (local.get $by) (f32.const 0.015)) (local.get $ay)))
                        (if (f32.gt (local.get $inv_gap) (f32.const 0.0))
                          (then
                            (local.set $ay (f32.add (local.get $ay) (f32.div (f32.mul (local.get $inv_gap) (local.get $wa)) (local.get $wsum))))
                            (local.set $by (f32.sub (local.get $by) (f32.div (f32.mul (local.get $inv_gap) (local.get $wb)) (local.get $wsum))))
                          )
                        )
                      )
                    )

                    (f32.store offset=49152 (local.get $a_off) (f32.add (local.get $ax) (f32.mul (local.get $dx) (local.get $ca))))
                    (f32.store offset=53248 (local.get $a_off) (local.get $ay))
                    (f32.store offset=57344 (local.get $a_off) (f32.add (local.get $az) (f32.mul (local.get $dz) (local.get $ca))))
                    (f32.store offset=49152 (local.get $b_off) (f32.sub (local.get $bx) (f32.mul (local.get $dx) (local.get $cb))))
                    (f32.store offset=53248 (local.get $b_off) (local.get $by))
                    (f32.store offset=57344 (local.get $b_off) (f32.sub (local.get $bz) (f32.mul (local.get $dz) (local.get $cb))))
                  )
                )
              )
            )
          )
        )
        (local.set $c     (i32.add (local.get $c) (i32.const 1)))
        (local.set $c_ptr (i32.add (local.get $c_ptr) (i32.const 24)))
        (br $next)
      )
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 7. Two-Way Coupling: Elastic Snap-Back, Static Grip & Skindentation
  ;; -------------------------------------------------------------------------
  (func $couple_stocking_and_skin
    (local $s_cols i32)
    (local $s_rows i32)
    (local $s_thigh_n i32)
    (local $st_cols i32)
    (local $st_rows i32)
    (local $st_thigh_n i32)
    (local $y_top f32)
    (local $y_bot f32)
    (local $y_span f32)
    (local $cuff_tight f32)
    (local $thigh i32)
    (local $s_base i32)
    (local $st_base i32)
    (local $r i32)
    (local $c i32)
    (local $idx i32)
    (local $off i32)
    (local $cx f32)
    (local $cy f32)
    (local $cz f32)
    (local $pmask f32)
    (local $rf f32)
    (local $sr i32)
    (local $sr1 i32)
    (local $ft f32)
    (local $o0 i32)
    (local $o1 i32)
    (local $skinL f32)
    (local $skinR f32)
    (local $targetX f32)
    (local $tear f32)
    (local $bunch f32)
    (local $k_wrap f32)
    (local $tz f32)
    (local $cuff_y f32)
    (local $tight f32)
    (local $s_idx i32)
    (local $s_off i32)
    (local $s_im_raw f32)
    (local $s_im_xy f32)
    (local $s_im_z f32)
    (local $sy f32)
    (local $dy f32)
    (local $midX f32)
    (local $w f32)

    (local.set $s_cols     (i32.load (i32.const 106528)))
    (local.set $s_rows     (i32.load (i32.const 106532)))
    (local.set $s_thigh_n  (i32.mul (local.get $s_cols) (local.get $s_rows)))
    (local.set $st_cols    (i32.load (i32.const 106544)))
    (local.set $st_rows    (i32.load (i32.const 106548)))
    (local.set $st_thigh_n (i32.mul (local.get $st_cols) (local.get $st_rows)))
    (local.set $cuff_tight (f32.load (i32.const 106556)))
    (local.set $y_top      (f32.load (i32.const 106568)))
    (local.set $y_bot      (f32.load (i32.const 106572)))
    (local.set $y_span     (f32.sub (local.get $y_top) (local.get $y_bot)))

    (local.set $thigh (i32.const 0))
    (block $th_done
      (loop $th_loop
        (br_if $th_done (i32.ge_u (local.get $thigh) (i32.const 2)))
        (local.set $s_base  (i32.mul (local.get $thigh) (local.get $s_thigh_n)))
        (local.set $st_base (i32.mul (local.get $thigh) (local.get $st_thigh_n)))

        (local.set $r (i32.const 0))
        (block $r_done
          (loop $r_loop
            (br_if $r_done (i32.ge_u (local.get $r) (local.get $st_rows)))
            (local.set $c (i32.const 0))
            (block $c_done
              (loop $c_loop
                (br_if $c_done (i32.ge_u (local.get $c) (local.get $st_cols)))
                (local.set $idx (i32.add (local.get $st_base) (i32.add (i32.mul (local.get $r) (local.get $st_cols)) (local.get $c))))
                (local.set $off (i32.shl (local.get $idx) (i32.const 2)))

                (if (f32.gt (f32.load offset=73728 (local.get $off)) (f32.const 0.0))
                  (then
                    (local.set $cx    (f32.load offset=49152 (local.get $off)))
                    (local.set $cy    (f32.load offset=53248 (local.get $off)))
                    (local.set $cz    (f32.load offset=57344 (local.get $off)))
                    (local.set $tear  (f32.load offset=90112 (local.get $off)))
                    (local.set $bunch (f32.load offset=86016 (local.get $off)))
                    (local.set $pmask (f32.load offset=98304 (local.get $off)))

                    (local.set $cy (f32.min (f32.sub (local.get $y_top) (f32.const 0.14)) (f32.max (local.get $y_bot) (local.get $cy))))
                    (f32.store offset=53248 (local.get $off) (local.get $cy))

                    (local.set $rf
                      (f32.mul (f32.div (f32.sub (local.get $y_top) (local.get $cy)) (local.get $y_span))
                               (f32.convert_i32_s (i32.sub (local.get $s_rows) (i32.const 1)))))
                    (local.set $rf (f32.min (f32.sub (f32.convert_i32_s (local.get $s_rows)) (f32.const 1.001))
                                            (f32.max (f32.const 0.0) (local.get $rf))))
                    (local.set $sr  (i32.trunc_f32_s (local.get $rf)))
                    (local.set $sr1 (i32.add (local.get $sr) (i32.const 1)))
                    (local.set $ft  (f32.sub (local.get $rf) (f32.convert_i32_s (local.get $sr))))

                    (local.set $o0 (i32.shl (i32.add (local.get $s_base) (i32.mul (local.get $sr)  (local.get $s_cols))) (i32.const 2)))
                    (local.set $o1 (i32.shl (i32.add (local.get $s_base) (i32.mul (local.get $sr1) (local.get $s_cols))) (i32.const 2)))
                    (local.set $skinL
                      (f32.add (f32.load offset=0 (local.get $o0))
                               (f32.mul (f32.sub (f32.load offset=0 (local.get $o1)) (f32.load offset=0 (local.get $o0))) (local.get $ft))))

                    (local.set $o0 (i32.add (local.get $o0) (i32.shl (i32.sub (local.get $s_cols) (i32.const 1)) (i32.const 2))))
                    (local.set $o1 (i32.add (local.get $o1) (i32.shl (i32.sub (local.get $s_cols) (i32.const 1)) (i32.const 2))))
                    (local.set $skinR
                      (f32.add (f32.load offset=0 (local.get $o0))
                               (f32.mul (f32.sub (f32.load offset=0 (local.get $o1)) (f32.load offset=0 (local.get $o0))) (local.get $ft))))

                    (local.set $targetX
                      (f32.add (local.get $skinL)
                               (f32.mul (f32.load offset=77824 (local.get $off)) (f32.sub (local.get $skinR) (local.get $skinL)))))

                    ;; Wrap hugs thigh tightly when not pinched -> drops to 0 when pulled away!
                    (if (i32.or (i32.eqz (local.get $c)) (i32.eq (local.get $c) (i32.sub (local.get $st_cols) (i32.const 1))))
                      (then (local.set $k_wrap (f32.const 0.62)))
                      (else (local.set $k_wrap (f32.const 0.30)))
                    )
                    ;; Release pulled vertices completely from thigh contour while pinched!
                    (local.set $k_wrap (f32.mul (local.get $k_wrap) (f32.max (f32.const 0.0) (f32.sub (f32.const 1.0) (local.get $pmask)))))
                    (local.set $k_wrap (f32.mul (local.get $k_wrap) (f32.max (f32.const 0.05) (f32.sub (f32.const 1.0) (f32.mul (local.get $tear) (f32.const 0.90))))))

                    (f32.store offset=49152 (local.get $off)
                      (f32.add (local.get $cx) (f32.mul (f32.sub (local.get $targetX) (local.get $cx)) (local.get $k_wrap))))

                    ;; Accordion Z-pleats + elastic hug back to skin after pinch release
                    (local.set $tz (f32.add (f32.const 0.008) (f32.mul (f32.min (f32.const 0.85) (local.get $bunch)) (f32.const 0.068))))
                    (if (i32.eqz (i32.and (local.get $r) (i32.const 1)))
                      (then (local.set $tz (f32.add (local.get $tz) (f32.mul (f32.min (f32.const 0.85) (local.get $bunch)) (f32.const 0.042)))))
                    )
                    (if (f32.lt (local.get $pmask) (f32.const 0.45))
                      (then
                        (local.set $cz (f32.add (local.get $cz) (f32.mul (f32.sub (local.get $tz) (local.get $cz)) (f32.const 0.22))))
                      )
                    )
                    (local.set $cz (f32.min (f32.const 0.38) (f32.max (f32.const 0.0) (local.get $cz))))
                    (f32.store offset=57344 (local.get $off) (local.get $cz))

                    ;; Strong static skin friction prevents ANY slipping during JIGGLE or PRESS!
                    (if (f32.lt (local.get $pmask) (f32.const 0.12))
                      (then
                        (f32.store offset=65536 (local.get $off)
                          (f32.add (f32.load offset=65536 (local.get $off))
                                   (f32.mul (f32.sub (local.get $cy) (f32.load offset=65536 (local.get $off))) (f32.const 0.85))))
                        (f32.store offset=61440 (local.get $off)
                          (f32.add (f32.load offset=61440 (local.get $off))
                                   (f32.mul (f32.sub (f32.load offset=49152 (local.get $off)) (f32.load offset=61440 (local.get $off))) (f32.const 0.55))))
                      )
                    )
                  )
                )

                (local.set $c (i32.add (local.get $c) (i32.const 1)))
                (br $c_loop)
              )
            )
            (local.set $r (i32.add (local.get $r) (i32.const 1)))
            (br $r_loop)
          )
        )

        ;; Dynamic Skindentation following cuff height (relaxes if cuff is pulled away or torn)
        (local.set $c (i32.const 0))
        (block $sk_c_done
          (loop $sk_c_loop
            (br_if $sk_c_done (i32.ge_u (local.get $c) (local.get $st_cols)))
            (local.set $off (i32.shl (i32.add (local.get $st_base) (local.get $c)) (i32.const 2)))
            (local.set $cuff_y (f32.load offset=53248 (local.get $off)))
            (local.set $tight
              (f32.mul (local.get $cuff_tight)
                (f32.mul
                  (f32.max (f32.const 0.0) (f32.sub (f32.const 1.0) (f32.mul (f32.load offset=90112 (local.get $off)) (f32.const 0.90))))
                  (f32.max (f32.const 0.0) (f32.sub (f32.const 1.0) (f32.load offset=98304 (local.get $off)))))))

            (if (f32.gt (local.get $tight) (f32.const 0.01))
              (then
                (local.set $sr (i32.const 1))
                (block $sk_r_done
                  (loop $sk_r_loop
                    (br_if $sk_r_done (i32.ge_u (local.get $sr) (i32.sub (local.get $s_rows) (i32.const 1))))
                    (local.set $s_idx    (i32.add (local.get $s_base) (i32.add (i32.mul (local.get $sr) (local.get $s_cols)) (local.get $c))))
                    (local.set $s_off    (i32.shl (local.get $s_idx) (i32.const 2)))
                    (local.set $s_im_raw (f32.load offset=32768 (local.get $s_off)))
                    (local.set $s_im_xy  (f32.max (f32.const 0.0) (local.get $s_im_raw)))
                    (if (f32.ge (local.get $s_im_raw) (f32.const 0.0))
                      (then (local.set $s_im_z (f32.max (f32.const 0.34) (local.get $s_im_raw))))
                      (else (local.set $s_im_z (f32.const 0.0)))
                    )
                    (local.set $sy (f32.load offset=4096 (local.get $s_off)))
                    (local.set $dy (f32.sub (local.get $sy) (local.get $cuff_y)))

                    (local.set $o0 (i32.shl (i32.add (local.get $s_base) (i32.mul (local.get $sr) (local.get $s_cols))) (i32.const 2)))
                    (local.set $o1 (i32.add (local.get $o0) (i32.shl (i32.sub (local.get $s_cols) (i32.const 1)) (i32.const 2))))
                    (local.set $midX (f32.mul (f32.const 0.5) (f32.add (f32.load offset=24576 (local.get $o0)) (f32.load offset=24576 (local.get $o1)))))

                    (if (f32.lt (f32.abs (local.get $dy)) (f32.const 0.082))
                      (then
                        (local.set $w (f32.sub (f32.const 1.0) (f32.div (f32.abs (local.get $dy)) (f32.const 0.082))))
                        (local.set $w (f32.mul (local.get $w) (local.get $w)))
                        (f32.store offset=8192 (local.get $s_off)
                          (f32.sub (f32.load offset=8192 (local.get $s_off)) (f32.mul (local.get $tight) (f32.mul (f32.mul (local.get $w) (local.get $s_im_z)) (f32.const 0.056)))))
                        (f32.store offset=0 (local.get $s_off)
                          (f32.add (f32.load offset=0 (local.get $s_off))
                                   (f32.mul (f32.sub (local.get $midX) (f32.load offset=0 (local.get $s_off)))
                                            (f32.mul (local.get $tight) (f32.mul (f32.mul (local.get $w) (local.get $s_im_xy)) (f32.const 0.052))))))
                      )
                    )

                    (if (i32.and (f32.gt (local.get $dy) (f32.const 0.014)) (f32.lt (local.get $dy) (f32.const 0.22)))
                      (then
                        (local.set $w (f32.sub (f32.const 1.0) (f32.div (f32.abs (f32.sub (local.get $dy) (f32.const 0.115))) (f32.const 0.105))))
                        (local.set $w (f32.mul (local.get $w) (local.get $w)))
                        (f32.store offset=8192 (local.get $s_off)
                          (f32.add (f32.load offset=8192 (local.get $s_off)) (f32.mul (local.get $tight) (f32.mul (f32.mul (local.get $w) (local.get $s_im_z)) (f32.const 0.038)))))
                        (f32.store offset=0 (local.get $s_off)
                          (f32.sub (f32.load offset=0 (local.get $s_off))
                                   (f32.mul (f32.sub (local.get $midX) (f32.load offset=0 (local.get $s_off)))
                                            (f32.mul (local.get $tight) (f32.mul (f32.mul (local.get $w) (local.get $s_im_xy)) (f32.const 0.036))))))
                      )
                    )

                    (local.set $sr (i32.add (local.get $sr) (i32.const 1)))
                    (br $sk_r_loop)
                  )
                )
              )
            )
            (local.set $c (i32.add (local.get $c) (i32.const 1)))
            (br $sk_c_loop)
          )
        )

        (local.set $thigh (i32.add (local.get $thigh) (i32.const 1)))
        (br $th_loop)
      )
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 8. Skin Surface Tension (Jacobi Laplacian on Z-depth)
  ;; -------------------------------------------------------------------------
  (func $smooth_skin_z
    (local $cols i32)
    (local $rows i32)
    (local $n_bytes i32)
    (local $off i32)
    (local $thigh i32)
    (local $base i32)
    (local $r i32)
    (local $c i32)
    (local $idx i32)
    (local $zc f32)
    (local $avg f32)

    (local.set $cols    (i32.load (i32.const 106528)))
    (local.set $rows    (i32.load (i32.const 106532)))
    (local.set $n_bytes (i32.shl (i32.load (i32.const 106496)) (i32.const 2)))

    (local.set $off (i32.const 0))
    (block $cp_done
      (loop $cp_loop
        (br_if $cp_done (i32.ge_u (local.get $off) (local.get $n_bytes)))
        (v128.store offset=40960 (local.get $off) (v128.load offset=8192 (local.get $off)))
        (local.set $off (i32.add (local.get $off) (i32.const 16)))
        (br $cp_loop)
      )
    )

    (local.set $thigh (i32.const 0))
    (block $th_done
      (loop $th_loop
        (br_if $th_done (i32.ge_u (local.get $thigh) (i32.const 2)))
        (local.set $base (i32.mul (local.get $thigh) (i32.mul (local.get $cols) (local.get $rows))))

        (local.set $r (i32.const 1))
        (block $r_done
          (loop $r_loop
            (br_if $r_done (i32.ge_u (local.get $r) (i32.sub (local.get $rows) (i32.const 1))))
            (local.set $c (i32.const 1))
            (block $c_done
              (loop $c_loop
                (br_if $c_done (i32.ge_u (local.get $c) (i32.sub (local.get $cols) (i32.const 1))))
                (local.set $idx (i32.add (local.get $base) (i32.add (i32.mul (local.get $r) (local.get $cols)) (local.get $c))))
                (local.set $off (i32.shl (local.get $idx) (i32.const 2)))

                (local.set $zc (f32.load offset=40960 (local.get $off)))
                (local.set $avg
                  (f32.mul (f32.const 0.25)
                    (f32.add
                      (f32.add
                        (f32.load offset=40960 (i32.sub (local.get $off) (i32.const 4)))
                        (f32.load offset=40960 (i32.add (local.get $off) (i32.const 4))))
                      (f32.add
                        (f32.load offset=40960 (i32.sub (local.get $off) (i32.shl (local.get $cols) (i32.const 2))))
                        (f32.load offset=40960 (i32.add (local.get $off) (i32.shl (local.get $cols) (i32.const 2))))))))

                (f32.store offset=8192 (local.get $off)
                  (f32.add (local.get $zc) (f32.mul (f32.sub (local.get $avg) (local.get $zc)) (f32.const 0.28))))

                (local.set $c (i32.add (local.get $c) (i32.const 1)))
                (br $c_loop)
              )
            )
            (local.set $r (i32.add (local.get $r) (i32.const 1)))
            (br $r_loop)
          )
        )
        (local.set $thigh (i32.add (local.get $thigh) (i32.const 1)))
        (br $th_loop)
      )
    )
  )

  ;; -------------------------------------------------------------------------
  ;; Exported: Full two-layer physics step
  ;; -------------------------------------------------------------------------
  (func (export "step")
    (local $iter i32)
    (local $substeps i32)

    (call $verlet_skin_simd)
    (call $verlet_stocking_simd)
    (call $apply_touches)

    (local.set $substeps (i32.load (i32.const 106504)))
    (local.set $iter (i32.const 0))
    (block $s_done
      (loop $s_loop
        (br_if $s_done (i32.ge_u (local.get $iter) (local.get $substeps)))
        (call $solve_skin_constraints (local.get $iter))
        (call $solve_thigh_collision)
        (call $solve_stocking_constraints (local.get $iter))
        (local.set $iter (i32.add (local.get $iter) (i32.const 1)))
        (br $s_loop)
      )
    )

    (call $couple_stocking_and_skin)
    (call $smooth_skin_z)
  )

  ;; -------------------------------------------------------------------------
  ;; Exported: Fleshy wave around stationary femur bone (stockings stay put!)
  ;; -------------------------------------------------------------------------
  (func (export "slap_impulse") (param $tx f32) (param $ty f32) (param $power f32)
    (local $off i32)
    (local $n_bytes i32)
    (local $im f32)
    (local $rx f32)
    (local $ry f32)
    (local $d f32)
    (local $w f32)

    (local.set $n_bytes (i32.shl (i32.load (i32.const 106496)) (i32.const 2)))
    (local.set $off (i32.const 0))
    (block $done
      (loop $next
        (br_if $done (i32.ge_u (local.get $off) (local.get $n_bytes)))
        (local.set $im (f32.max (f32.const 0.0) (f32.load offset=32768 (local.get $off))))
        (if (f32.gt (local.get $im) (f32.const 0.0))
          (then
            (local.set $rx (f32.sub (f32.load offset=0 (local.get $off)) (local.get $tx)))
            (local.set $ry (f32.sub (f32.load offset=4096 (local.get $off)) (local.get $ty)))
            (local.set $d  (f32.sqrt (f32.add (f32.mul (local.get $rx) (local.get $rx)) (f32.mul (local.get $ry) (local.get $ry)))))
            (if (f32.lt (local.get $d) (f32.const 0.62))
              (then
                (local.set $w (f32.sub (f32.const 1.0) (f32.div (local.get $d) (f32.const 0.62))))
                (local.set $w (f32.mul (f32.mul (local.get $w) (local.get $w)) (local.get $im)))
                (f32.store offset=12288 (local.get $off)
                  (f32.sub (f32.load offset=12288 (local.get $off))
                           (f32.mul (local.get $w) (f32.mul (local.get $power) (f32.const 0.045)))))
                (f32.store offset=20480 (local.get $off)
                  (f32.add (f32.load offset=20480 (local.get $off))
                           (f32.mul (local.get $w) (f32.mul (f32.abs (local.get $power)) (f32.const 0.15)))))
              )
            )
          )
        )
        (local.set $off (i32.add (local.get $off) (i32.const 4)))
        (br $next)
      )
    )
  )
)
