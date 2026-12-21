(module
  ;; 4 pages = 256 KB linear memory (SoA layout, 256-byte aligned arrays)
  ;; 0x0000 (0)     : pos_x[N]       0x3C00 (15360) : rest_x[N]
  ;; 0x0A00 (2560)  : pos_y[N]       0x4600 (17920) : rest_y[N]
  ;; 0x1400 (5120)  : pos_z[N]       0x5000 (20480) : inv_mass[N]
  ;; 0x1E00 (7680)  : old_x[N]       0x5A00 (23040) : stiff_home[N]
  ;; 0x2800 (10240) : old_y[N]       0x6400 (25600) : touches[4] (32B each)
  ;; 0x3200 (12800) : old_z[N]       0x6500 (25856) : config block
  ;; 0x7000 (28672) : constraints[]  0x18000 (98304): z_scratch[N]
  (memory (export "memory") 4)

  ;; -------------------------------------------------------------------------
  ;; 1. SIMD128 Verlet Integration (X, Y, Z-depth) — 4 vertices per iteration
  ;; -------------------------------------------------------------------------
  (func $verlet_simd
    (local $off i32)
    (local $n_bytes i32)
    (local $damp_v v128)
    (local $grav_v v128)
    (local $z_stiff_v v128)
    (local $z_damp_v v128)
    (local $zero_v v128)
    (local $vmax_xy v128)
    (local $vmin_xy v128)
    (local $vmax_z v128)
    (local $vmin_z v128)
    (local $z_lo v128)
    (local $z_hi v128)
    (local $im v128)
    (local $mask v128)
    (local $sh v128)
    (local $p v128)
    (local $o v128)
    (local $v v128)
    (local $r v128)
    (local $f v128)
    (local $np v128)

    (local.set $n_bytes (i32.shl (i32.load (i32.const 25856)) (i32.const 2)))
    (local.set $damp_v    (f32x4.splat (f32.load (i32.const 25868))))
    (local.set $grav_v    (f32x4.splat (f32.load (i32.const 25872))))
    (local.set $z_stiff_v (f32x4.splat (f32.load (i32.const 25876))))
    (local.set $z_damp_v  (f32x4.splat (f32.load (i32.const 25880))))
    (local.set $zero_v    (f32x4.splat (f32.const 0.0)))
    (local.set $vmax_xy   (f32x4.splat (f32.const 0.07)))
    (local.set $vmin_xy   (f32x4.splat (f32.const -0.07)))
    (local.set $vmax_z    (f32x4.splat (f32.const 0.14)))
    (local.set $vmin_z    (f32x4.splat (f32.const -0.14)))
    (local.set $z_lo      (f32x4.splat (f32.const -0.85)))
    (local.set $z_hi      (f32x4.splat (f32.const 0.65)))
    (local.set $off       (i32.const 0))

    (block $done
      (loop $next
        (br_if $done (i32.ge_u (local.get $off) (local.get $n_bytes)))

        (local.set $im   (v128.load offset=20480 (local.get $off)))
        (local.set $mask (f32x4.gt (local.get $im) (local.get $zero_v)))
        (local.set $sh   (v128.load offset=23040 (local.get $off)))

        ;; --- X axis ---
        (local.set $p (v128.load offset=0 (local.get $off)))
        (local.set $o (v128.load offset=7680 (local.get $off)))
        (local.set $v (f32x4.mul (f32x4.sub (local.get $p) (local.get $o)) (local.get $damp_v)))
        (local.set $v (f32x4.min (local.get $vmax_xy) (f32x4.max (local.get $vmin_xy) (local.get $v))))
        (v128.store offset=7680 (local.get $off) (local.get $p))
        (local.set $r (v128.load offset=15360 (local.get $off)))
        (local.set $f (f32x4.mul (f32x4.sub (local.get $r) (local.get $p)) (local.get $sh)))
        (local.set $np (f32x4.add (local.get $p) (v128.and (f32x4.add (local.get $v) (f32x4.mul (local.get $f) (local.get $im))) (local.get $mask))))
        (v128.store offset=0 (local.get $off) (local.get $np))

        ;; --- Y axis ---
        (local.set $p (v128.load offset=2560 (local.get $off)))
        (local.set $o (v128.load offset=10240 (local.get $off)))
        (local.set $v (f32x4.mul (f32x4.sub (local.get $p) (local.get $o)) (local.get $damp_v)))
        (local.set $v (f32x4.min (local.get $vmax_xy) (f32x4.max (local.get $vmin_xy) (local.get $v))))
        (v128.store offset=10240 (local.get $off) (local.get $p))
        (local.set $r (v128.load offset=17920 (local.get $off)))
        (local.set $f (f32x4.add (f32x4.mul (f32x4.sub (local.get $r) (local.get $p)) (local.get $sh)) (local.get $grav_v)))
        (local.set $np (f32x4.add (local.get $p) (v128.and (f32x4.add (local.get $v) (f32x4.mul (local.get $f) (local.get $im))) (local.get $mask))))
        (v128.store offset=2560 (local.get $off) (local.get $np))

        ;; --- Z depth axis (2.5D dimples & jiggle) ---
        (local.set $p (v128.load offset=5120 (local.get $off)))
        (local.set $o (v128.load offset=12800 (local.get $off)))
        (local.set $v (f32x4.mul (f32x4.sub (local.get $p) (local.get $o)) (local.get $z_damp_v)))
        (local.set $v (f32x4.min (local.get $vmax_z) (f32x4.max (local.get $vmin_z) (local.get $v))))
        (v128.store offset=12800 (local.get $off) (local.get $p))
        (local.set $f (f32x4.mul (f32x4.neg (local.get $p)) (local.get $z_stiff_v)))
        (local.set $np (f32x4.add (local.get $p) (v128.and (f32x4.add (local.get $v) (local.get $f)) (local.get $mask))))
        (local.set $np (f32x4.min (local.get $z_hi) (f32x4.max (local.get $z_lo) (local.get $np))))
        (v128.store offset=5120 (local.get $off) (local.get $np))

        (local.set $off (i32.add (local.get $off) (i32.const 16)))
        (br $next)
      )
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 2. SIMD128 Multi-Touch Poke, Drag & Surrounding Bulge Ring (up to 4)
  ;; -------------------------------------------------------------------------
  (func $apply_touches_simd
    (local $t i32)
    (local $t_ptr i32)
    (local $off i32)
    (local $n_bytes i32)
    (local $tx_v v128)
    (local $ty_v v128)
    (local $dx_v v128)
    (local $dy_v v128)
    (local $inv_rad_v v128)
    (local $str_v v128)
    (local $zero_v v128)
    (local $one_v v128)
    (local $eps_v v128)
    (local $drag_k v128)
    (local $push_k v128)
    (local $poke_k v128)
    (local $ring_c v128)
    (local $ring_iw v128)
    (local $ring_k v128)
    (local $px v128)
    (local $py v128)
    (local $pz v128)
    (local $im v128)
    (local $rx v128)
    (local $ry v128)
    (local $dist v128)
    (local $u v128)
    (local $t1 v128)
    (local $w v128)
    (local $w_im v128)
    (local $push v128)
    (local $rt v128)

    (local.set $n_bytes (i32.shl (i32.load (i32.const 25856)) (i32.const 2)))
    (local.set $zero_v  (f32x4.splat (f32.const 0.0)))
    (local.set $one_v   (f32x4.splat (f32.const 1.0)))
    (local.set $eps_v   (f32x4.splat (f32.const 0.0001)))
    (local.set $drag_k  (f32x4.splat (f32.const 0.72)))
    (local.set $push_k  (f32x4.splat (f32.const 0.018)))
    (local.set $poke_k  (f32x4.splat (f32.const 0.095)))
    (local.set $ring_c  (f32x4.splat (f32.const 1.12)))
    (local.set $ring_iw (f32x4.splat (f32.const 1.55)))
    (local.set $ring_k  (f32x4.splat (f32.const 0.026)))

    (local.set $t (i32.const 0))
    (block $t_done
      (loop $t_loop
        (br_if $t_done (i32.ge_u (local.get $t) (i32.const 4)))
        (local.set $t_ptr (i32.add (i32.const 25600) (i32.shl (local.get $t) (i32.const 5))))

        (if (f32.gt (f32.load offset=0 (local.get $t_ptr)) (f32.const 0.5))
          (then
            (local.set $tx_v      (f32x4.splat (f32.load offset=4 (local.get $t_ptr))))
            (local.set $ty_v      (f32x4.splat (f32.load offset=8 (local.get $t_ptr))))
            (local.set $dx_v      (f32x4.splat (f32.load offset=12 (local.get $t_ptr))))
            (local.set $dy_v      (f32x4.splat (f32.load offset=16 (local.get $t_ptr))))
            (local.set $inv_rad_v (f32x4.splat (f32.div (f32.const 1.0) (f32.load offset=20 (local.get $t_ptr)))))
            (local.set $str_v     (f32x4.splat (f32.load offset=28 (local.get $t_ptr))))

            (local.set $off (i32.const 0))
            (block $v_done
              (loop $v_loop
                (br_if $v_done (i32.ge_u (local.get $off) (local.get $n_bytes)))

                (local.set $im (v128.load offset=20480 (local.get $off)))
                (local.set $px (v128.load offset=0 (local.get $off)))
                (local.set $py (v128.load offset=2560 (local.get $off)))
                (local.set $pz (v128.load offset=5120 (local.get $off)))

                (local.set $rx (f32x4.sub (local.get $px) (local.get $tx_v)))
                (local.set $ry (f32x4.sub (local.get $py) (local.get $ty_v)))
                (local.set $dist
                  (f32x4.sqrt
                    (f32x4.add
                      (f32x4.add (f32x4.mul (local.get $rx) (local.get $rx))
                                 (f32x4.mul (local.get $ry) (local.get $ry)))
                      (local.get $eps_v))))
                (local.set $u (f32x4.mul (local.get $dist) (local.get $inv_rad_v)))

                ;; Quadratic falloff inside finger radius
                (local.set $t1   (f32x4.max (local.get $zero_v) (f32x4.sub (local.get $one_v) (local.get $u))))
                (local.set $w    (f32x4.mul (local.get $t1) (local.get $t1)))
                (local.set $w_im (f32x4.mul (local.get $w) (local.get $im)))

                ;; Radial squish aside + grab drag
                (local.set $push
                  (f32x4.div
                    (f32x4.mul (f32x4.mul (local.get $w_im) (local.get $t1))
                               (f32x4.mul (local.get $push_k) (local.get $str_v)))
                    (local.get $dist)))

                (local.set $px
                  (f32x4.add
                    (f32x4.add (local.get $px) (f32x4.mul (local.get $dx_v) (f32x4.mul (local.get $w_im) (local.get $drag_k))))
                    (f32x4.mul (local.get $rx) (local.get $push))))
                (local.set $py
                  (f32x4.add
                    (f32x4.add (local.get $py) (f32x4.mul (local.get $dy_v) (f32x4.mul (local.get $w_im) (local.get $drag_k))))
                    (f32x4.mul (local.get $ry) (local.get $push))))

                ;; Inward dimple under finger
                (local.set $pz
                  (f32x4.sub (local.get $pz)
                             (f32x4.mul (local.get $w_im) (f32x4.mul (local.get $poke_k) (local.get $str_v)))))

                ;; Surrounding displaced flesh bulge ring
                (local.set $rt
                  (f32x4.max (local.get $zero_v)
                    (f32x4.sub (local.get $one_v)
                      (f32x4.mul (f32x4.abs (f32x4.sub (local.get $u) (local.get $ring_c)))
                                 (local.get $ring_iw)))))
                (local.set $pz
                  (f32x4.add (local.get $pz)
                    (f32x4.mul (f32x4.mul (f32x4.mul (local.get $rt) (local.get $rt)) (local.get $im))
                               (f32x4.mul (local.get $ring_k) (local.get $str_v)))))

                (v128.store offset=0 (local.get $off) (local.get $px))
                (v128.store offset=2560 (local.get $off) (local.get $py))
                (v128.store offset=5120 (local.get $off) (local.get $pz))

                (local.set $off (i32.add (local.get $off) (i32.const 16)))
                (br $v_loop)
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
  ;; 3. PBD Distance Constraints + Poisson Volume Bulge (X/Y -> Z coupling)
  ;; -------------------------------------------------------------------------
  (func $solve_constraints (param $iter i32)
    (local $c i32)
    (local $c_count i32)
    (local $c_ptr i32)
    (local $vol_gain f32)
    (local $a_off i32)
    (local $b_off i32)
    (local $rest f32)
    (local $stiff f32)
    (local $wa f32)
    (local $wb f32)
    (local $wsum f32)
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

    (local.set $c_count  (i32.load (i32.const 25860)))
    (local.set $vol_gain (f32.load (i32.const 25884)))
    (local.set $c        (i32.const 0))
    (local.set $c_ptr    (i32.const 28672))

    (block $done
      (loop $next
        (br_if $done (i32.ge_u (local.get $c) (local.get $c_count)))

        (local.set $a_off (i32.shl (i32.load offset=0 (local.get $c_ptr)) (i32.const 2)))
        (local.set $b_off (i32.shl (i32.load offset=4 (local.get $c_ptr)) (i32.const 2)))
        (local.set $wa    (f32.load offset=20480 (local.get $a_off)))
        (local.set $wb    (f32.load offset=20480 (local.get $b_off)))
        (local.set $wsum  (f32.add (local.get $wa) (local.get $wb)))

        (if (f32.gt (local.get $wsum) (f32.const 0.0))
          (then
            (local.set $rest  (f32.load offset=8 (local.get $c_ptr)))
            (local.set $stiff (f32.load offset=12 (local.get $c_ptr)))
            (local.set $ax    (f32.load offset=0 (local.get $a_off)))
            (local.set $ay    (f32.load offset=2560 (local.get $a_off)))
            (local.set $bx    (f32.load offset=0 (local.get $b_off)))
            (local.set $by    (f32.load offset=2560 (local.get $b_off)))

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
            (f32.store offset=2560 (local.get $a_off) (f32.add (local.get $ay) (f32.mul (local.get $dy) (local.get $ca))))
            (f32.store offset=0    (local.get $b_off) (f32.sub (local.get $bx) (f32.mul (local.get $dx) (local.get $cb))))
            (f32.store offset=2560 (local.get $b_off) (f32.sub (local.get $by) (f32.mul (local.get $dy) (local.get $cb))))

            ;; Poisson volume conservation on first substep: compression -> +Z bulge
            (if (i32.eqz (local.get $iter))
              (then
                (if (f32.gt (local.get $rest) (f32.const 0.001))
                  (then
                    (local.set $strain (f32.div (f32.sub (local.get $rest) (local.get $dist)) (local.get $rest)))
                    (local.set $strain (f32.min (f32.const 0.35) (f32.max (f32.const -0.35) (local.get $strain))))
                    (local.set $dz (f32.mul (f32.mul (local.get $strain) (local.get $vol_gain)) (f32.const 0.042)))
                    (f32.store offset=5120 (local.get $a_off)
                      (f32.add (f32.load offset=5120 (local.get $a_off)) (f32.mul (local.get $dz) (local.get $wa))))
                    (f32.store offset=5120 (local.get $b_off)
                      (f32.add (f32.load offset=5120 (local.get $b_off)) (f32.mul (local.get $dz) (local.get $wb))))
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
  ;; 4. Soft Thigh-to-Thigh Midline Collision & Contact Squish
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

    (local.set $cols    (i32.load (i32.const 25888)))
    (local.set $rows    (i32.load (i32.const 25892)))
    (local.set $thigh_n (i32.mul (local.get $cols) (local.get $rows)))
    (local.set $r       (i32.const 1))

    (block $done
      (loop $next
        (br_if $done (i32.ge_u (local.get $r) (i32.sub (local.get $rows) (i32.const 1))))

        ;; Left inner edge (col = cols - 1) vs Right inner edge (col = 0)
        (local.set $lo (i32.shl (i32.add (i32.mul (local.get $r) (local.get $cols)) (i32.sub (local.get $cols) (i32.const 1))) (i32.const 2)))
        (local.set $ro (i32.shl (i32.add (local.get $thigh_n) (i32.mul (local.get $r) (local.get $cols))) (i32.const 2)))

        (local.set $lx (f32.load offset=0 (local.get $lo)))
        (local.set $rx (f32.load offset=0 (local.get $ro)))
        (local.set $pen (f32.sub (local.get $lx) (f32.sub (local.get $rx) (f32.const 0.012))))

        (if (f32.gt (local.get $pen) (f32.const 0.0))
          (then
            (local.set $half  (f32.mul (local.get $pen) (f32.const 0.5)))
            (local.set $bulge (f32.min (f32.const 0.06) (f32.mul (local.get $pen) (f32.const 0.35))))
            (f32.store offset=0 (local.get $lo) (f32.sub (local.get $lx) (local.get $half)))
            (f32.store offset=0 (local.get $ro) (f32.add (local.get $rx) (local.get $half)))
            (f32.store offset=5120 (local.get $lo) (f32.add (f32.load offset=5120 (local.get $lo)) (local.get $bulge)))
            (f32.store offset=5120 (local.get $ro) (f32.add (f32.load offset=5120 (local.get $ro)) (local.get $bulge)))
          )
        )

        (local.set $r (i32.add (local.get $r) (i32.const 1)))
        (br $next)
      )
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 5. Surface Tension (Symmetric Jacobi Laplacian on Z-depth)
  ;; -------------------------------------------------------------------------
  (func $smooth_z_surface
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

    (local.set $cols    (i32.load (i32.const 25888)))
    (local.set $rows    (i32.load (i32.const 25892)))
    (local.set $n_bytes (i32.shl (i32.load (i32.const 25856)) (i32.const 2)))

    ;; Copy pos_z -> scratch via SIMD128
    (local.set $off (i32.const 0))
    (block $cp_done
      (loop $cp_loop
        (br_if $cp_done (i32.ge_u (local.get $off) (local.get $n_bytes)))
        (v128.store offset=98304 (local.get $off) (v128.load offset=5120 (local.get $off)))
        (local.set $off (i32.add (local.get $off) (i32.const 16)))
        (br $cp_loop)
      )
    )

    ;; Smooth interior Z vertices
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

                (local.set $zc (f32.load offset=98304 (local.get $off)))
                (local.set $avg
                  (f32.mul (f32.const 0.25)
                    (f32.add
                      (f32.add
                        (f32.load offset=98304 (i32.sub (local.get $off) (i32.const 4)))
                        (f32.load offset=98304 (i32.add (local.get $off) (i32.const 4))))
                      (f32.add
                        (f32.load offset=98304 (i32.sub (local.get $off) (i32.shl (local.get $cols) (i32.const 2))))
                        (f32.load offset=98304 (i32.add (local.get $off) (i32.shl (local.get $cols) (i32.const 2))))))))

                (f32.store offset=5120 (local.get $off)
                  (f32.add (local.get $zc) (f32.mul (f32.sub (local.get $avg) (local.get $zc)) (f32.const 0.24))))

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
  ;; Exported: Full physics step
  ;; -------------------------------------------------------------------------
  (func (export "step")
    (local $iter i32)
    (local $substeps i32)

    (call $verlet_simd)
    (call $apply_touches_simd)

    (local.set $substeps (i32.load (i32.const 25864)))
    (local.set $iter (i32.const 0))
    (block $s_done
      (loop $s_loop
        (br_if $s_done (i32.ge_u (local.get $iter) (local.get $substeps)))
        (call $solve_constraints (local.get $iter))
        (call $solve_thigh_collision)
        (local.set $iter (i32.add (local.get $iter) (i32.const 1)))
        (br $s_loop)
      )
    )
    (call $smooth_z_surface)
  )

  ;; -------------------------------------------------------------------------
  ;; Exported: Physical slap / jiggle impulse at (x, y)
  ;; -------------------------------------------------------------------------
  (func (export "slap_impulse") (param $tx f32) (param $ty f32) (param $power f32)
    (local $off i32)
    (local $n_bytes i32)
    (local $im f32)
    (local $rx f32)
    (local $ry f32)
    (local $d f32)
    (local $w f32)

    (local.set $n_bytes (i32.shl (i32.load (i32.const 25856)) (i32.const 2)))
    (local.set $off (i32.const 0))
    (block $done
      (loop $next
        (br_if $done (i32.ge_u (local.get $off) (local.get $n_bytes)))
        (local.set $im (f32.load offset=20480 (local.get $off)))
        (if (f32.gt (local.get $im) (f32.const 0.0))
          (then
            (local.set $rx (f32.sub (f32.load offset=0 (local.get $off)) (local.get $tx)))
            (local.set $ry (f32.sub (f32.load offset=2560 (local.get $off)) (local.get $ty)))
            (local.set $d  (f32.sqrt (f32.add (f32.mul (local.get $rx) (local.get $rx)) (f32.mul (local.get $ry) (local.get $ry)))))
            (if (f32.lt (local.get $d) (f32.const 0.55))
              (then
                (local.set $w (f32.sub (f32.const 1.0) (f32.div (local.get $d) (f32.const 0.55))))
                (local.set $w (f32.mul (f32.mul (local.get $w) (local.get $w)) (local.get $im)))
                ;; Inject velocity by shifting old_x and old_z
                (f32.store offset=7680 (local.get $off)
                  (f32.sub (f32.load offset=7680 (local.get $off))
                           (f32.mul (local.get $w) (f32.mul (local.get $power) (f32.const 0.045)))))
                (f32.store offset=12800 (local.get $off)
                  (f32.add (f32.load offset=12800 (local.get $off))
                           (f32.mul (local.get $w) (f32.mul (local.get $power) (f32.const 0.16)))))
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
