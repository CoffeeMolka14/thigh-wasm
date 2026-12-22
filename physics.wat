(module
  ;; 28 pages = 1,835,008 B linear memory (v0.8 Studio ABI, 16384B aligned SoA)
  ;; SKIN (S_N=2464, 28x44 per thigh, base=0, slot stride=16384B = 1<<14):
  ;;   0:pos_x 1:pos_y 2:pos_z 3:vel_x 4:vel_y 5:vel_z 6:prev_x 7:prev_y 8:prev_z
  ;;   9:rest_x 10:rest_y 11:inv_mass 12:stiff_home 13:z_scratch 14:flush
  ;;   15:pos_z_slow 16:cuff_mark 17:max_depth 18:comp (poke compression/blanching)
  ;; STOCKING (C_N=2240, 28x40 per thigh, base=311296 = 0x4C000, slot stride=16384B):
  ;;   0:pos_x 1:pos_y 2:pos_z 3:vel_x 4:vel_y 5:vel_z 6:prev_x 7:prev_y 8:prev_z
  ;;   9:inv_mass 10:u_param 11:stretch 12:bunch 13:tear 14:run 15:pinch_mask
  ;;   16:tension 17:grab_ox 18:grab_oy 19:pull_x 20:pull_y
  ;; IO/QUEUES:
  ;;   655360 (0xA0000): touches[4] (64B: +0 act, +4 x, +8 y, +12 dx, +16 dy,
  ;;                     +20 rad, +24 mode(0=Press,1=Pinch360,2=Slide,3=Scissors),
  ;;                     +28 grab_idx, +32 extra, +36 str, +40 unzip_hint, +44 sx, +48 sy)
  ;;   659456 (0xA1000): cfg[32] (4B each; inputs 0..21, telemetry outputs 22..31)
  ;;   663552 (0xA2000): run_heads[32] (32B each)
  ;; CONSTRAINTS:
  ;;   720896  (0xB0000): skin_constraints[] (24B each: a,b,rest,alpha,lambda,flags)
  ;;   1179648 (0x120000): stock_constraints[] (32B each: a,b,rest,alpha,max_f,lambda,flags,bhp)
  (memory (export "memory") 28)

  (global $Z    f32 (f32.const 0.0))
  (global $ONE  f32 (f32.const 1.0))
  (global $HALF f32 (f32.const 0.5))
  (global $CFG  i32 (i32.const 659456))
  (global $CB   i32 (i32.const 311296))

  (global $pending_slap (mut f32) (f32.const 0.0))
  (global $rip_cd       (mut f32) (f32.const 0.0))
  (global $unzip_on     (mut i32) (i32.const 0))
  (global $unzip_x      (mut f32) (f32.const 0.0))
  (global $unzip_y      (mut f32) (f32.const 0.0))
  (global $unzip_spd    (mut f32) (f32.const 0.0))

  ;; --- Compact Math & Memory Helpers ---
  (func $ci (param $k i32) (result i32) (i32.load offset=659456 (i32.shl (local.get $k) (i32.const 2))))
  (func $cf (param $k i32) (result f32) (f32.load offset=659456 (i32.shl (local.get $k) (i32.const 2))))
  (func $clamp (param $v f32) (param $lo f32) (param $hi f32) (result f32)
    (f32.min (local.get $hi) (f32.max (local.get $lo) (local.get $v))))
  (func $hypot2 (param $dx f32) (param $dy f32) (result f32)
    (f32.sqrt (f32.add (f32.mul (local.get $dx) (local.get $dx)) (f32.mul (local.get $dy) (local.get $dy)))))
  (func $fall2 (param $d f32) (param $r f32) (result f32)
    (local $t f32)
    (local.set $t (f32.max (global.get $Z) (f32.sub (global.get $ONE) (f32.div (f32.abs (local.get $d)) (local.get $r)))))
    (f32.mul (local.get $t) (local.get $t)))
  (func $slot (param $p i32) (param $s i32) (result i32)
    (i32.add (local.get $p) (i32.shl (local.get $s) (i32.const 14))))
  (func $add_s (param $p i32) (param $s i32) (param $dv f32)
    (local $a i32)
    (f32.store (local.tee $a (call $slot (local.get $p) (local.get $s))) (f32.add (f32.load (local.get $a)) (local.get $dv))))
  (func $max_at (param $a i32) (param $v f32)
    (f32.store (local.get $a) (f32.max (f32.load (local.get $a)) (local.get $v))))
  (func $max_s (param $p i32) (param $s i32) (param $v f32)
    (call $max_at (call $slot (local.get $p) (local.get $s)) (local.get $v)))
  (func $lerp_s (param $p i32) (param $s i32) (param $targ f32) (param $k f32)
    (local $a i32) (local $c f32)
    (local.set $c (f32.load (local.tee $a (call $slot (local.get $p) (local.get $s)))))
    (f32.store (local.get $a) (f32.add (local.get $c) (f32.mul (f32.sub (local.get $targ) (local.get $c)) (local.get $k)))))
  (func $lerp_mem (param $a i32) (param $b i32) (param $t f32) (result f32)
    (local $va f32)
    (f32.add (local.tee $va (f32.load (local.get $a))) (f32.mul (f32.sub (f32.load (local.get $b)) (local.get $va)) (local.get $t))))
  (func $inc_cfg (param $k i32) (result i32)
    (local $a i32) (local $v i32)
    (local.set $a (i32.add (global.get $CFG) (i32.shl (local.get $k) (i32.const 2))))
    (i32.store (local.get $a) (local.tee $v (i32.add (i32.load (local.get $a)) (i32.const 1))))
    (local.get $v))
  (func $record_rip (param $mx f32) (param $my f32) (result i32)
    (f32.store offset=112 (global.get $CFG) (local.get $mx))
    (f32.store offset=116 (global.get $CFG) (local.get $my))
    (drop (call $inc_cfg (i32.const 24)))
    (call $inc_cfg (i32.const 17)))
  (func $inv1 (param $r f32) (param $h f32) (result v128)
    (f32x4.splat (f32.div (global.get $ONE) (f32.add (global.get $ONE) (f32.mul (local.get $r) (local.get $h))))))
  (func $simd_cm (param $v v128) (param $lim f32) (param $m v128) (result v128)
    (v128.and (f32x4.min (f32x4.splat (local.get $lim)) (f32x4.max (f32x4.splat (f32.neg (local.get $lim))) (local.get $v))) (local.get $m)))

  ;; -------------------------------------------------------------------------
  ;; Exported: Reset async ladder run-heads queue (32 x 32B = 1024B at 663552)
  ;; -------------------------------------------------------------------------
  (func (export "reset_runs")
    (local $off i32) (local $z v128)
    (local.set $z (f32x4.splat (global.get $Z)))
    (loop $next
      (v128.store offset=663552 (local.get $off) (local.get $z))
      (br_if $next (i32.lt_u (local.tee $off (i32.add (local.get $off) (i32.const 16))) (i32.const 1024)))
    )
    (i32.store offset=120 (global.get $CFG) (i32.const 0))
  )

  ;; -------------------------------------------------------------------------
  ;; Spawn subtle localized ladder run-head (NEVER overwrites cuff rows 0..3!)
  ;; -------------------------------------------------------------------------
  (func $spawn_run_head (param $th i32) (param $col i32) (param $row i32) (param $dir f32) (param $e0 f32)
    (local $i i32) (local $ptr i32) (local $best i32) (local $min_e f32) (local $e f32) (local $trf f32)
    (if (i32.le_s (local.get $row) (i32.const 4)) (then (return)))
    (local.set $trf   (f32.add (f32.convert_i32_s (local.get $row)) (global.get $HALF)))
    (local.set $best  (i32.const -1))
    (local.set $min_e (f32.const 99.0))
    (local.set $ptr   (i32.const 663552))
    (loop $scan
      (if (i32.load (local.get $ptr))
        (then
          (if (i32.and
                (i32.and (i32.eq (i32.load offset=4 (local.get $ptr)) (local.get $th))
                         (i32.eq (i32.load offset=8 (local.get $ptr)) (local.get $col)))
                (i32.and (f32.eq (f32.load offset=16 (local.get $ptr)) (local.get $dir))
                         (f32.le (f32.abs (f32.sub (f32.load offset=12 (local.get $ptr)) (local.get $trf))) (f32.const 3.0))))
            (then
              (call $max_at (i32.add (local.get $ptr) (i32.const 20)) (f32.const 5.2))
              (call $max_at (i32.add (local.get $ptr) (i32.const 24)) (local.get $e0))
              (return)
            )
          )
          (if (f32.lt (local.tee $e (f32.load offset=24 (local.get $ptr))) (local.get $min_e))
            (then (local.set $min_e (local.get $e)) (local.set $best (local.get $ptr)))
          )
        )
        (else
          (if (f32.gt (local.get $min_e) (f32.const -1.0))
            (then (local.set $min_e (f32.const -2.0)) (local.set $best (local.get $ptr)))
          )
        )
      )
      (local.set $ptr (i32.add (local.get $ptr) (i32.const 32)))
      (br_if $scan (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 32)))
    )
    (if (i32.ge_s (local.get $best) (i32.const 0))
      (then
        (i32.store offset=0  (local.get $best) (i32.const 1))
        (i32.store offset=4  (local.get $best) (local.get $th))
        (i32.store offset=8  (local.get $best) (local.get $col))
        (f32.store offset=12 (local.get $best) (local.get $trf))
        (f32.store offset=16 (local.get $best) (local.get $dir))
        (f32.store offset=20 (local.get $best) (f32.const 4.6))
        (f32.store offset=24 (local.get $best) (local.get $e0))
        (i32.store offset=28 (local.get $best) (local.get $row))
      )
    )
  )

  ;; Only spawn occasional short runs (~20-25% of tear events, ~6% per constraint), NOT giant stripes on every rip!
  (func $maybe_spawn_run (param $v i32) (param $force_run i32)
    (local $cols i32) (local $th_n i32) (local $th i32) (local $rem i32) (local $r i32) (local $c i32) (local $h i32)
    (local.set $cols (call $ci (i32.const 12)))
    (local.set $th_n (i32.mul (local.get $cols) (call $ci (i32.const 13))))
    (local.set $th   (i32.div_u (local.get $v) (local.get $th_n)))
    (local.set $rem  (i32.rem_u (local.get $v) (local.get $th_n)))
    (local.set $r    (i32.div_u (local.get $rem) (local.get $cols)))
    (local.set $c    (i32.rem_u (local.get $rem) (local.get $cols)))
    (if (i32.le_s (local.get $r) (i32.const 4)) (then (return)))
    (local.set $h (i32.and (i32.add (i32.mul (local.get $v) (i32.const 31)) (i32.mul (local.get $r) (i32.const 17))) (i32.const 15)))
    ;; ~6.25% per snapped constraint -> ~22% of multi-constraint snags spawn ONE subtle short run!
    (if (i32.or (local.get $force_run) (i32.eqz (local.get $h)))
      (then
        (call $max_at (i32.add (global.get $CB) (i32.add (i32.shl (local.get $v) (i32.const 2)) (i32.const 229376))) (f32.const 0.65))
        (call $spawn_run_head (local.get $th) (local.get $c) (local.get $r)
          (select (global.get $ONE) (f32.const -1.0) (i32.and (local.get $v) (i32.const 1))) (f32.const 0.36))
      )
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 1. SIMD128 XPBD Skin Predict (3-Layer Biomechanics + Compression Blanching)
  ;; -------------------------------------------------------------------------
  (func $predict_skin_simd (param $h f32)
    (local $off i32) (local $end i32)
    (local $hv v128) (local $idxy v128) (local $idz v128) (local $grav v128) (local $zst v128)
    (local $zv v128) (local $ov v128) (local $fdec v128) (local $cdec v128) (local $fg v128) (local $schg v128) (local $srel v128) (local $mrel v128)
    (local $im v128) (local $imp v128) (local $xym v128) (local $zm v128) (local $md v128)
    (local $px v128) (local $py v128) (local $pz v128) (local $dx v128) (local $dy v128) (local $knl v128) (local $zs v128) (local $v v128)

    (local.set $end  (i32.shl (call $ci (i32.const 0)) (i32.const 2)))
    (local.set $hv   (f32x4.splat (local.get $h)))
    (local.set $idxy (call $inv1 (call $cf (i32.const 3)) (local.get $h)))
    (local.set $idz  (call $inv1 (call $cf (i32.const 6)) (local.get $h)))
    (local.set $grav (f32x4.splat (call $cf (i32.const 4))))
    (local.set $zst  (f32x4.splat (call $cf (i32.const 5))))
    (local.set $zv   (f32x4.splat (global.get $Z)))
    (local.set $ov   (f32x4.splat (global.get $ONE)))
    (local.set $fdec (call $inv1 (f32.const 0.72) (local.get $h)))
    (local.set $cdec (call $inv1 (f32.const 9.5)  (local.get $h)))
    (local.set $fg   (f32x4.splat (f32.mul (f32.const 2.8) (local.get $h))))
    (local.set $schg (f32x4.splat (f32.div (local.get $h) (f32.add (f32.const 0.45) (local.get $h)))))
    (local.set $srel (call $inv1 (f32.const 0.32) (local.get $h)))
    (local.set $mrel (call $inv1 (f32.const 0.28) (local.get $h)))

    (loop $next
      (local.set $im  (v128.load offset=180224 (local.get $off)))
      (local.set $imp (f32x4.max (local.get $im) (local.get $zv)))
      (local.set $xym (f32x4.gt  (local.get $im) (local.get $zv)))
      (local.set $zm  (f32x4.ge  (local.get $im) (local.get $zv)))
      (local.set $md  (v128.load offset=278528 (local.get $off)))

      (v128.store offset=98304  (local.get $off) (local.tee $px (v128.load offset=0     (local.get $off))))
      (v128.store offset=114688 (local.get $off) (local.tee $py (v128.load offset=16384 (local.get $off))))
      (v128.store offset=131072 (local.get $off) (local.tee $pz (v128.load offset=32768 (local.get $off))))

      ;; Hyperelastic fascia restoring spring
      (local.set $dx (f32x4.sub (v128.load offset=147456 (local.get $off)) (local.get $px)))
      (local.set $dy (f32x4.sub (v128.load offset=163840 (local.get $off)) (local.get $py)))
      (local.set $knl
        (f32x4.min (f32x4.splat (f32.const 2100.0))
          (f32x4.mul (v128.load offset=196608 (local.get $off))
            (f32x4.add (local.get $ov)
              (f32x4.mul (f32x4.add (f32x4.mul (local.get $dx) (local.get $dx)) (f32x4.mul (local.get $dy) (local.get $dy)))
                         (f32x4.splat (f32.const 95.0)))))))

      ;; X predict
      (local.set $v (call $simd_cm
        (f32x4.add (f32x4.mul (v128.load offset=49152 (local.get $off)) (local.get $idxy))
                   (f32x4.mul (f32x4.mul (f32x4.mul (local.get $dx) (local.get $knl)) (local.get $imp)) (local.get $hv)))
        (f32.const 2.5) (local.get $xym)))
      (v128.store offset=0 (local.get $off) (f32x4.add (local.get $px) (f32x4.mul (local.get $v) (local.get $hv))))

      ;; Y predict
      (local.set $v (call $simd_cm
        (f32x4.add (f32x4.mul (v128.load offset=65536 (local.get $off)) (local.get $idxy))
                   (f32x4.mul (f32x4.mul (f32x4.add (f32x4.mul (local.get $dy) (local.get $knl)) (local.get $grav)) (local.get $imp)) (local.get $hv)))
        (f32.const 2.5) (local.get $xym)))
      (v128.store offset=16384 (local.get $off) (f32x4.add (local.get $py) (f32x4.mul (local.get $v) (local.get $hv))))

      ;; Z predict: progressive nonlinear muscle/bone stop (soft adipose -> firm muscle -> solid femur!)
      (local.set $knl (f32x4.min (f32x4.splat (f32.const 2600.0))
        (f32x4.mul (local.get $zst)
          (f32x4.add (local.get $ov)
            (f32x4.mul (f32x4.div (f32x4.mul (local.get $pz) (local.get $pz))
                                  (f32x4.max (f32x4.splat (f32.const 0.0020)) (f32x4.mul (local.get $md) (local.get $md))))
                       (f32x4.splat (f32.const 3.6)))))))
      (local.set $v (call $simd_cm
        (f32x4.add (f32x4.mul (v128.load offset=81920 (local.get $off)) (local.get $idz))
                   (f32x4.mul (f32x4.mul (f32x4.neg (local.get $pz)) (local.get $knl)) (local.get $hv)))
        (f32.const 4.2) (local.get $zm)))
      (local.set $pz (f32x4.min (f32x4.splat (f32.const 0.28))
        (f32x4.max (f32x4.neg (local.get $md)) (f32x4.add (local.get $pz) (f32x4.mul (local.get $v) (local.get $hv))))))
      (v128.store offset=32768 (local.get $off) (local.get $pz))

      ;; Reactive hyperemia flush (warms skin gently after deep pressure)
      (v128.store offset=229376 (local.get $off)
        (f32x4.min (local.get $ov)
          (f32x4.add (f32x4.mul (v128.load offset=229376 (local.get $off)) (local.get $fdec))
                     (f32x4.mul (f32x4.max (local.get $zv) (f32x4.sub (f32x4.neg (local.get $pz)) (f32x4.splat (f32.const 0.06)))) (local.get $fg)))))

      ;; Active compression / blanching decays fast when finger lifts!
      (v128.store offset=294912 (local.get $off) (f32x4.mul (v128.load offset=294912 (local.get $off)) (local.get $cdec)))

      ;; Viscoelastic slow creep Z (charges under compression, relaxes over ~3.1s)
      (local.set $zs (v128.load offset=245760 (local.get $off)))
      (v128.store offset=245760 (local.get $off)
        (v128.and
          (f32x4.min
            (f32x4.add (local.get $zs) (f32x4.mul (f32x4.sub
              (v128.and (f32x4.max (f32x4.splat (f32.const -0.20)) (f32x4.min (local.get $zv) (f32x4.mul (local.get $pz) (f32x4.splat (f32.const 0.52)))))
                        (f32x4.lt (local.get $pz) (f32x4.splat (f32.const -0.022))))
              (local.get $zs)) (local.get $schg)))
            (f32x4.mul (local.get $zs) (local.get $srel)))
          (local.get $zm)))

      ;; Lingering cuff mark decay (~3.5s)
      (v128.store offset=262144 (local.get $off) (f32x4.mul (v128.load offset=262144 (local.get $off)) (local.get $mrel)))

      (br_if $next (i32.lt_u (local.tee $off (i32.add (local.get $off) (i32.const 16))) (local.get $end)))
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 2. SIMD128 XPBD Stocking Predict + Field Decays (incl. pull_x/y)
  ;; -------------------------------------------------------------------------
  (func $predict_stocking_simd (param $h f32)
    (local $p i32) (local $end i32) (local $hv v128) (local $idxy v128) (local $idz v128)
    (local $zv v128) (local $sd v128) (local $bd v128) (local $md v128) (local $m v128) (local $pos v128)

    (local.set $p    (global.get $CB))
    (local.set $end  (i32.add (global.get $CB) (i32.shl (call $ci (i32.const 10)) (i32.const 2))))
    (local.set $hv   (f32x4.splat (local.get $h)))
    (local.set $idxy (call $inv1 (call $cf (i32.const 14)) (local.get $h)))
    (local.set $idz  (call $inv1 (f32.const 18.0) (local.get $h)))
    (local.set $zv   (f32x4.splat (global.get $Z)))
    (local.set $sd   (call $inv1 (f32.const 20.0) (local.get $h)))
    (local.set $bd   (call $inv1 (f32.const 11.0) (local.get $h)))
    (local.set $md   (call $inv1 (f32.const 10.5) (local.get $h)))

    (loop $next
      (local.set $m (f32x4.gt (v128.load offset=147456 (local.get $p)) (local.get $zv)))

      ;; X
      (v128.store offset=98304 (local.get $p) (local.tee $pos (v128.load offset=0 (local.get $p))))
      (v128.store offset=0 (local.get $p) (f32x4.add (local.get $pos)
        (f32x4.mul (call $simd_cm (f32x4.mul (v128.load offset=49152 (local.get $p)) (local.get $idxy)) (f32.const 5.5) (local.get $m)) (local.get $hv))))
      ;; Y
      (v128.store offset=114688 (local.get $p) (local.tee $pos (v128.load offset=16384 (local.get $p))))
      (v128.store offset=16384 (local.get $p) (f32x4.add (local.get $pos)
        (f32x4.mul (call $simd_cm (f32x4.mul (v128.load offset=65536 (local.get $p)) (local.get $idxy)) (f32.const 5.5) (local.get $m)) (local.get $hv))))
      ;; Z
      (v128.store offset=131072 (local.get $p) (local.tee $pos (v128.load offset=32768 (local.get $p))))
      (v128.store offset=32768 (local.get $p) (f32x4.add (local.get $pos)
        (f32x4.mul (call $simd_cm (f32x4.mul (v128.load offset=81920 (local.get $p)) (local.get $idz)) (f32.const 5.5) (local.get $m)) (local.get $hv))))

      ;; Field decays: stretch(+180224), bunch(+196608), pinch_mask(+245760), pull_x(+311296), pull_y(+327680)
      (v128.store offset=180224 (local.get $p) (f32x4.mul (v128.load offset=180224 (local.get $p)) (local.get $sd)))
      (v128.store offset=196608 (local.get $p) (f32x4.mul (v128.load offset=196608 (local.get $p)) (local.get $bd)))
      (v128.store offset=245760 (local.get $p) (f32x4.mul (v128.load offset=245760 (local.get $p)) (local.get $md)))
      (v128.store offset=311296 (local.get $p) (f32x4.mul (v128.load offset=311296 (local.get $p)) (local.get $sd)))
      (v128.store offset=327680 (local.get $p) (f32x4.mul (v128.load offset=327680 (local.get $p)) (local.get $sd)))

      (br_if $next (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 16))) (local.get $end)))
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 3. Pre-Step Edge-Unzipping, Contact-Only Friction & Precision Tailor Scissors (Mode 3)
  ;; -------------------------------------------------------------------------
  (func $check_touch_tools (param $dt f32)
    (local $t i32) (local $tp i32) (local $tx f32) (local $ty f32) (local $dx f32) (local $dy f32) (local $mode f32)
    (local $mlen f32) (local $spd f32) (local $i i32) (local $c_n i32) (local $p i32)
    (local $d f32) (local $bv i32) (local $bd f32) (local $min_c f32)
    (local $cols i32) (local $th_n i32) (local $rem i32)
    ;; Scissors constraint slice locals
    (local $ptr i32) (local $end i32) (local $fl i32) (local $a i32) (local $b i32) (local $ao i32) (local $bo i32) (local $mx f32) (local $my f32)
    (local $px0 f32) (local $py0 f32) (local $seg2 f32) (local $proj f32) (local $cx_s f32) (local $cy_s f32) (local $edx f32) (local $edy f32) (local $cdist f32) (local $ctear f32)

    (global.set $unzip_on (i32.const 0))
    (local.set $c_n  (call $ci (i32.const 10)))
    (local.set $cols (call $ci (i32.const 12)))
    (local.set $th_n (i32.mul (local.get $cols) (call $ci (i32.const 13))))
    (local.set $tp   (i32.const 655360))

    (loop $t_loop
      (if (f32.gt (f32.load (local.get $tp)) (global.get $HALF))
        (then
          (local.set $tx   (f32.load offset=4  (local.get $tp)))
          (local.set $ty   (f32.load offset=8  (local.get $tp)))
          (local.set $dx   (f32.load offset=12 (local.get $tp)))
          (local.set $dy   (f32.load offset=16 (local.get $tp)))
          (local.set $mode (f32.load offset=24 (local.get $tp)))
          (local.set $mlen (call $hypot2 (local.get $dx) (local.get $dy)))
          (local.set $spd  (f32.div (local.get $mlen) (local.get $dt)))

          ;; Mode 3: Precision Tailor Scissors (razor-sharp segment cut, NEVER cuts indestructible cuff rows 0..3!)
          (if (i32.and (f32.gt (local.get $mode) (f32.const 2.5)) (f32.gt (local.get $mlen) (f32.const 0.002)))
            (then
              (local.set $px0  (f32.sub (local.get $tx) (local.get $dx)))
              (local.set $py0  (f32.sub (local.get $ty) (local.get $dy)))
              (local.set $seg2 (f32.max (f32.const 0.000001) (f32.add (f32.mul (local.get $dx) (local.get $dx)) (f32.mul (local.get $dy) (local.get $dy)))))
              (local.set $ptr  (i32.const 1179648))
              (local.set $end  (i32.add (i32.const 1179648) (i32.shl (call $ci (i32.const 11)) (i32.const 5))))
              (loop $sc_l
                (local.set $fl (i32.load offset=24 (local.get $ptr)))
                ;; Active intact/bridged sheer constraint, STRICTLY NOT cuff (flags & 4 == 0)!
                (if (i32.and (i32.ne (i32.and (local.get $fl) (i32.const 17)) (i32.const 0))
                             (i32.eqz (i32.and (local.get $fl) (i32.const 4))))
                  (then
                    (local.set $a (i32.load offset=0 (local.get $ptr)))
                    (local.set $b (i32.load offset=4 (local.get $ptr)))
                    ;; Hard guard indestructible cuff/lace rows 0..3 directly via row index!
                    (if (i32.and (i32.ge_u (i32.div_u (i32.rem_u (local.get $a) (local.get $th_n)) (local.get $cols)) (i32.const 4))
                                 (i32.ge_u (i32.div_u (i32.rem_u (local.get $b) (local.get $th_n)) (local.get $cols)) (i32.const 4)))
                      (then
                        (local.set $ao (i32.add (global.get $CB) (i32.shl (local.get $a) (i32.const 2))))
                        (local.set $bo (i32.add (global.get $CB) (i32.shl (local.get $b) (i32.const 2))))
                        (local.set $mx (f32.mul (global.get $HALF) (f32.add (f32.load (local.get $ao)) (f32.load (local.get $bo)))))
                        (local.set $my (f32.mul (global.get $HALF) (f32.add (f32.load offset=16384 (local.get $ao)) (f32.load offset=16384 (local.get $bo)))))
                        ;; Closest point on swipe segment (px0,py0)->(tx,ty)
                        (local.set $proj (call $clamp
                          (f32.div (f32.add (f32.mul (f32.sub (local.get $mx) (local.get $px0)) (local.get $dx))
                                            (f32.mul (f32.sub (local.get $my) (local.get $py0)) (local.get $dy)))
                                   (local.get $seg2))
                          (global.get $Z) (global.get $ONE)))
                        (local.set $cx_s (f32.add (local.get $px0) (f32.mul (local.get $dx) (local.get $proj))))
                        (local.set $cy_s (f32.add (local.get $py0) (f32.mul (local.get $dy) (local.get $proj))))
                        (if (f32.lt (local.tee $cdist (call $hypot2 (f32.sub (local.get $mx) (local.get $cx_s)) (f32.sub (local.get $my) (local.get $cy_s)))) (f32.const 0.025))
                          (then
                            (i32.store offset=24 (local.get $ptr) (i32.const 0))
                            (f32.store offset=28 (local.get $ptr) (global.get $Z))
                            ;; Distance-graded tear value for silky smooth non-staircased scissor slit!
                            (local.set $ctear (call $clamp (f32.sub (f32.const 1.05) (f32.mul (local.get $cdist) (f32.const 10.0))) (f32.const 0.72) (f32.const 0.98)))
                            (call $max_at (i32.add (local.get $ao) (i32.const 212992)) (local.get $ctear))
                            (call $max_at (i32.add (local.get $bo) (i32.const 212992)) (local.get $ctear))
                            ;; Gentle elastic relaxation parting of sliced edges so the cut visibly opens!
                            (local.set $edx (f32.mul (f32.sub (f32.load (local.get $bo)) (f32.load (local.get $ao))) (f32.const 0.24)))
                            (local.set $edy (f32.mul (f32.sub (f32.load offset=16384 (local.get $bo)) (f32.load offset=16384 (local.get $ao))) (f32.const 0.16)))
                            (if (f32.gt (f32.load offset=147456 (local.get $ao)) (global.get $Z))
                              (then (call $add_s (local.get $ao) (i32.const 0) (f32.neg (local.get $edx))) (call $add_s (local.get $ao) (i32.const 1) (f32.neg (local.get $edy)))))
                            (if (f32.gt (f32.load offset=147456 (local.get $bo)) (global.get $Z))
                              (then (call $add_s (local.get $bo) (i32.const 0) (local.get $edx)) (call $add_s (local.get $bo) (i32.const 1) (local.get $edy))))
                            (drop (call $record_rip (local.get $mx) (local.get $my)))
                          )
                        )
                      )
                    )
                  )
                )
                (br_if $sc_l (i32.lt_u (local.tee $ptr (i32.add (local.get $ptr) (i32.const 32))) (local.get $end)))
              )
            )
          )

          ;; Stocking proximity scan for contact-only friction & Mode 1 edge-unzipping
          (local.set $bv    (i32.const -1))
          (local.set $bd    (f32.const 0.12))
          (local.set $min_c (f32.const 0.14))
          (local.set $i     (i32.const 0))
          (local.set $p     (global.get $CB))
          (loop $vl
            (local.set $d (call $hypot2 (f32.sub (f32.load (local.get $p)) (local.get $tx))
                                        (f32.sub (f32.load offset=16384 (local.get $p)) (local.get $ty))))
            (if (f32.lt (local.get $d) (local.get $min_c)) (then (local.set $min_c (local.get $d))))
            (if (i32.and (f32.lt (local.get $d) (local.get $bd))
                  (i32.or (f32.gt (f32.load offset=212992 (local.get $p)) (f32.const 0.25))
                          (f32.gt (f32.load offset=229376 (local.get $p)) (f32.const 0.30))))
              (then (local.set $bd (local.get $d)) (local.set $bv (local.get $i)))
            )
            (local.set $p (i32.add (local.get $p) (i32.const 4)))
            (br_if $vl (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $c_n)))
          )

          ;; Contact-gated friction telemetry
          (if (i32.and (f32.gt (local.get $spd) (f32.const 0.04)) (f32.lt (local.get $min_c) (f32.const 0.13)))
            (then (call $max_at (i32.const 659564)
              (f32.min (global.get $ONE) (f32.mul (local.get $spd)
                (select (f32.const 0.34) (f32.const 0.14) (f32.ge (local.get $mode) (global.get $HALF)))))))
          )

          ;; Mode 1 ONLY: Gentle Continuous Edge-Unzipping along existing tear rim
          (if (i32.and (i32.ge_s (local.get $bv) (i32.const 0))
                (i32.and (i32.and (f32.gt (local.get $mode) (global.get $HALF)) (f32.lt (local.get $mode) (f32.const 1.5)))
                  (i32.or (f32.gt (local.get $mlen) (f32.const 0.003))
                    (i32.and (f32.gt (f32.load offset=40 (local.get $tp)) (global.get $HALF)) (f32.gt (local.get $spd) (f32.const 0.05))))))
            (then
              (global.set $unzip_on  (i32.const 1))
              (global.set $unzip_x   (local.get $tx))
              (global.set $unzip_y   (local.get $ty))
              (global.set $unzip_spd (local.get $spd))
              (f32.store offset=112 (global.get $CFG) (local.get $tx))
              (f32.store offset=116 (global.get $CFG) (local.get $ty))
              ;; Only spawn a short directional run if user deliberately swipes vertically along the tear!
              (if (f32.gt (f32.abs (local.get $dy)) (f32.mul (f32.abs (local.get $dx)) (f32.const 1.6)))
                (then
                  (local.set $rem (i32.rem_u (local.get $bv) (local.get $th_n)))
                  (call $spawn_run_head (i32.div_u (local.get $bv) (local.get $th_n))
                    (i32.rem_u (local.get $rem) (local.get $cols)) (i32.div_u (local.get $rem) (local.get $cols))
                    (select (global.get $ONE) (f32.const -1.0) (f32.lt (local.get $dy) (global.get $Z))) (f32.const 0.42))
                )
              )
            )
          )
        )
      )
      (local.set $tp (i32.add (local.get $tp) (i32.const 64)))
      (br_if $t_loop (i32.lt_u (local.tee $t (i32.add (local.get $t) (i32.const 1))) (i32.const 4)))
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 4. Multi-Touch (3 Distinct Physical Modes!):
  ;;    Mode 0 (НАЖАТЬ): 3-Layer Poke Compression (Epidermis blanch/wrinkle + Fat bulge + Muscle/Bone stop)
  ;;    Mode 1 (ЩИПОК):  Pure 360° Omnidirectional Stretch (UP/DOWN/L/R!) + 2-Way Skin Tug + Stress Vectors
  ;;    Mode 2 (СНЯТЬ):  Dedicated Smooth Vertical Roll-Down & Pull-Back-Up (ZERO accidental rips!)
  ;; -------------------------------------------------------------------------
  (func $apply_touches (param $h f32) (param $h2 f32) (param $inv_h2 f32) (param $dt f32) (param $inv_sub f32)
    (local $t i32) (local $tp i32) (local $off i32) (local $s_end i32) (local $c_n i32)
    (local $cols i32) (local $rows i32) (local $th_n i32) (local $s_cols i32) (local $s_rows i32) (local $s_th_n i32)
    (local $tx f32) (local $ty f32) (local $dx f32) (local $dy f32) (local $str f32) (local $mode f32)
    (local $sx f32) (local $sy f32) (local $px_d f32) (local $py_d f32) (local $pdist f32) (local $lift_s f32) (local $rel_s f32)
    (local $grab i32) (local $gr i32) (local $gc i32) (local $g_base i32) (local $g_th i32)
    (local $r i32) (local $c i32) (local $p i32)
    (local $dr_f f32) (local $dc_f f32) (local $gdist f32) (local $w f32) (local $fac f32)
    (local $tpx f32) (local $dy_sub f32) (local $pin_k f32) (local $pin_kz f32) (local $rx_s f32) (local $d_s f32)
    ;; SIMD Mode 0 press
    (local $tx_v v128) (local $ty_v v128) (local $dx_v v128) (local $dy_v v128)
    (local $irad v128) (local $str_v v128) (local $kcon v128) (local $kbul v128) (local $ksh v128)
    (local $zv v128) (local $ov v128) (local $px v128) (local $py v128) (local $pz v128) (local $prvz v128)
    (local $im v128) (local $imp v128) (local $zm v128) (local $md v128)
    (local $rx_v v128) (local $ry_v v128) (local $d2 v128) (local $dist v128) (local $u v128)
    (local $dome v128) (local $targ_z v128) (local $dz v128) (local $rt v128) (local $bul v128) (local $spr v128)

    (local.set $s_end  (i32.shl (call $ci (i32.const 0)) (i32.const 2)))
    (local.set $s_cols (call $ci (i32.const 8)))
    (local.set $s_rows (call $ci (i32.const 9)))
    (local.set $s_th_n (i32.mul (local.get $s_cols) (local.get $s_rows)))
    (local.set $c_n    (call $ci (i32.const 10)))
    (local.set $cols   (call $ci (i32.const 12)))
    (local.set $rows   (call $ci (i32.const 13)))
    (local.set $th_n   (i32.mul (local.get $cols) (local.get $rows)))
    (local.set $zv     (f32x4.splat (global.get $Z)))
    (local.set $ov     (f32x4.splat (global.get $ONE)))
    (local.set $kcon   (f32x4.splat (f32.div (f32.mul (f32.const 40.0) (local.get $h))
                                             (f32.add (global.get $ONE) (f32.mul (f32.const 40.0) (local.get $h))))))
    (local.set $kbul   (f32x4.splat (f32.div (f32.mul (f32.const 26.0) (local.get $h))
                                             (f32.add (global.get $ONE) (f32.mul (f32.const 26.0) (local.get $h))))))
    (local.set $ksh    (f32x4.splat (f32.mul (f32.const 16.0) (local.get $h2))))
    (local.set $pin_k  (f32.mul (f32.const 0.000024) (local.get $inv_h2)))
    (local.set $pin_kz (f32.mul (f32.const 0.000038) (local.get $inv_h2)))
    (local.set $tp     (i32.const 655360))

    (loop $t_loop
      (if (f32.gt (f32.load (local.get $tp)) (global.get $HALF))
        (then
          (local.set $tx   (f32.load offset=4  (local.get $tp)))
          (local.set $ty   (f32.load offset=8  (local.get $tp)))
          (local.set $dx   (f32.load offset=12 (local.get $tp)))
          (local.set $dy   (f32.load offset=16 (local.get $tp)))
          (local.set $mode (f32.load offset=24 (local.get $tp)))
          (local.set $grab (i32.load offset=28 (local.get $tp)))
          (local.set $str  (f32.load offset=36 (local.get $tp)))
          (local.set $sx   (f32.load offset=44 (local.get $tp)))
          (local.set $sy   (f32.load offset=48 (local.get $tp)))

          (if (f32.lt (local.get $mode) (global.get $HALF))
            (then
              ;; === MODE 0 (НАЖАТЬ): 3-LAYER POKE COMPRESSION (EPIDERMIS + FAT + MUSCLE/BONE) ===
              (local.set $tx_v  (f32x4.splat (local.get $tx)))
              (local.set $ty_v  (f32x4.splat (local.get $ty)))
              (local.set $dx_v  (f32x4.splat (f32.mul (f32.mul (call $clamp (local.get $dx) (f32.const -0.04) (f32.const 0.04)) (local.get $inv_sub)) (f32.const 0.16))))
              (local.set $dy_v  (f32x4.splat (f32.mul (f32.mul (call $clamp (local.get $dy) (f32.const -0.04) (f32.const 0.04)) (local.get $inv_sub)) (f32.const 0.16))))
              (local.set $irad  (f32x4.splat (f32.div (global.get $ONE) (f32.max (f32.const 0.05) (f32.load offset=20 (local.get $tp))))))
              (local.set $str_v (f32x4.splat (local.get $str)))
              (local.set $off   (i32.const 0))
              (loop $vl
                (local.set $im   (v128.load offset=180224 (local.get $off)))
                (local.set $imp  (f32x4.max (local.get $im) (local.get $zv)))
                (local.set $zm   (f32x4.ge  (local.get $im) (local.get $zv)))
                (local.set $md   (v128.load offset=278528 (local.get $off)))

                (local.set $px   (v128.load offset=0      (local.get $off)))
                (local.set $py   (v128.load offset=16384  (local.get $off)))
                (local.set $pz   (v128.load offset=32768  (local.get $off)))
                (local.set $prvz (v128.load offset=131072 (local.get $off)))

                (local.set $rx_v (f32x4.sub (local.get $px) (local.get $tx_v)))
                (local.set $ry_v (f32x4.sub (local.get $py) (local.get $ty_v)))
                (local.set $d2   (f32x4.add (f32x4.mul (local.get $rx_v) (local.get $rx_v)) (f32x4.mul (local.get $ry_v) (local.get $ry_v))))
                (local.set $dist (f32x4.sqrt (f32x4.add (local.get $d2) (f32x4.splat (f32.const 0.0001)))))
                (local.set $u    (f32x4.mul (local.get $dist) (local.get $irad)))

                ;; Rounded C2 fingertip pad dome: (1 - u^2)^2 for u < 1
                (local.set $dome (f32x4.max (local.get $zv) (f32x4.sub (local.get $ov) (f32x4.mul (local.get $u) (local.get $u)))))
                (local.set $dome (f32x4.mul (local.get $dome) (local.get $dome)))

                ;; Write active epidermal compression into s_comp (+294912) for skin blanching & micro-wrinkles!
                (v128.store offset=294912 (local.get $off)
                  (f32x4.max (v128.load offset=294912 (local.get $off))
                    (v128.and (f32x4.mul (local.get $dome) (local.get $str_v)) (local.get $zm))))

                ;; Layer 3 Bone/Muscle depth floor: deep plush yield over fat, hard progressive stop over femur!
                (local.set $targ_z (f32x4.neg (f32x4.mul (f32x4.mul (local.get $md) (local.get $dome)) (local.get $str_v))))
                (local.set $dz (v128.and
                  (f32x4.mul (f32x4.min (local.get $zv) (f32x4.sub (local.get $targ_z) (local.get $pz))) (local.get $kcon))
                  (local.get $zm)))
                (local.set $pz   (f32x4.add (local.get $pz)   (local.get $dz)))
                (local.set $prvz (f32x4.add (local.get $prvz) (f32x4.mul (local.get $dz) (f32x4.splat (f32.const 0.78)))))

                ;; Layer 2 Subcutaneous Fat Volume-Conserving Pillow Rim (u around 1.16, lush organic swell!)
                (local.set $rt (f32x4.max (local.get $zv) (f32x4.sub (local.get $ov)
                  (f32x4.mul (f32x4.abs (f32x4.sub (local.get $u) (f32x4.splat (f32.const 1.16)))) (f32x4.splat (f32.const 1.44))))))
                (local.set $rt (f32x4.mul (local.get $rt) (local.get $rt)))
                (local.set $bul (f32x4.mul (f32x4.mul (f32x4.mul (local.get $md) (f32x4.splat (f32.const 0.56)))
                                                      (f32x4.mul (local.get $rt) (local.get $str_v))) (local.get $imp)))
                (local.set $dz  (v128.and (f32x4.mul (f32x4.max (local.get $zv) (f32x4.sub (local.get $bul) (local.get $pz))) (local.get $kbul)) (local.get $zm)))
                (local.set $pz   (f32x4.add (local.get $pz)   (local.get $dz)))
                (local.set $prvz (f32x4.add (local.get $prvz) (f32x4.mul (local.get $dz) (f32x4.splat (f32.const 0.88)))))

                (v128.store offset=32768  (local.get $off) (local.get $pz))
                (v128.store offset=131072 (local.get $off) (local.get $prvz))

                ;; Subtle radial tissue squish outward + gentle tangential glide
                (local.set $spr (f32x4.div (f32x4.mul (f32x4.mul (f32x4.mul (local.get $dome) (local.get $u)) (local.get $imp))
                                                      (f32x4.mul (local.get $ksh) (local.get $str_v))) (local.get $dist)))
                (local.set $dome (f32x4.mul (local.get $dome) (local.get $imp)))
                (v128.store offset=0     (local.get $off) (f32x4.add (f32x4.add (local.get $px) (f32x4.mul (local.get $dx_v) (local.get $dome))) (f32x4.mul (local.get $rx_v) (local.get $spr))))
                (v128.store offset=16384 (local.get $off) (f32x4.add (f32x4.add (local.get $py) (f32x4.mul (local.get $dy_v) (local.get $dome))) (f32x4.mul (local.get $ry_v) (local.get $spr))))

                (br_if $vl (i32.lt_u (local.tee $off (i32.add (local.get $off) (i32.const 16))) (local.get $s_end)))
              )
            )
            (else
              (if (f32.lt (local.get $mode) (f32.const 1.5))
                (then
                  ;; === MODE 1 (ЩИПОК): PURE 360° OMNIDIRECTIONAL STRETCH (UP/DOWN/L/R!) ===
                  (if (i32.and (i32.ge_s (local.get $grab) (i32.const 0)) (i32.lt_s (local.get $grab) (local.get $c_n)))
                    (then
                      (local.set $g_th   (i32.div_u (local.get $grab) (local.get $th_n)))
                      (local.set $g_base (i32.mul (local.get $g_th) (local.get $th_n)))
                      (local.set $off    (i32.rem_u (local.get $grab) (local.get $th_n)))
                      (local.set $gr     (i32.div_u (local.get $off) (local.get $cols)))
                      (local.set $gc     (i32.rem_u (local.get $off) (local.get $cols)))
                      (local.set $px_d   (f32.sub (local.get $tx) (local.get $sx)))
                      (local.set $py_d   (f32.sub (local.get $ty) (local.get $sy)))
                      (local.set $pdist  (call $hypot2 (local.get $px_d) (local.get $py_d)))
                      (local.set $lift_s (f32.min (f32.const 0.28) (f32.mul (local.get $pdist) (f32.const 0.80))))
                      (local.set $rel_s  (call $clamp (f32.add (f32.const 0.22) (f32.mul (local.get $pdist) (f32.const 8.5))) (f32.const 0.22) (global.get $ONE)))

                      ;; Broad organic Gaussian-catenary tent drape (release radius 12.5, grip radius 3.4!)
                      (local.set $r (i32.const 0))
                      (loop $pr
                        (local.set $dr_f (f32.convert_i32_s (i32.sub (local.get $r) (local.get $gr))))
                        (if (f32.lt (f32.abs (local.get $dr_f)) (f32.const 12.5))
                          (then
                            (local.set $c (i32.const 0))
                            (local.set $p (i32.add (global.get $CB) (i32.shl (i32.add (local.get $g_base) (i32.mul (local.get $r) (local.get $cols))) (i32.const 2))))
                            (loop $pc
                              (if (f32.gt (f32.load offset=147456 (local.get $p)) (global.get $Z))
                                (then
                                  (local.set $dc_f (f32.convert_i32_s (i32.sub (local.get $c) (local.get $gc))))
                                  (if (f32.lt (local.tee $gdist (call $hypot2 (local.get $dr_f) (local.get $dc_f))) (f32.const 12.5))
                                    (then
                                      ;; Broad peel-off mask so fabric forms a graceful curved sheer tent, NOT a pointy spike!
                                      (local.set $w (f32.min (global.get $ONE) (f32.mul (f32.sub (global.get $ONE) (f32.div (local.get $gdist) (f32.const 12.5))) (f32.const 1.50))))
                                      (call $max_s (local.get $p) (i32.const 15) (f32.mul (local.get $w) (local.get $rel_s)))
                                      ;; Store radial pull vector into c_pull_x/y (+311296/+327680) for shader tension creases!
                                      (if (f32.gt (local.get $pdist) (f32.const 0.015))
                                        (then
                                          (call $lerp_s (local.get $p) (i32.const 19) (f32.mul (f32.div (local.get $px_d) (local.get $pdist)) (local.get $w)) (f32.const 0.45))
                                          (call $lerp_s (local.get $p) (i32.const 20) (f32.mul (f32.div (local.get $py_d) (local.get $pdist)) (local.get $w)) (f32.const 0.45))
                                        )
                                      )
                                      ;; Soft Gaussian-bell lift even outside fingertip center for curved tent silhouette!
                                      (local.set $tpx (f32.mul (f32.mul (local.get $w) (local.get $w)) (f32.mul (local.get $lift_s) (f32.const 0.72))))
                                      (if (f32.gt (local.get $tpx) (f32.load offset=32768 (local.get $p)))
                                        (then (call $lerp_s (local.get $p) (i32.const 2) (local.get $tpx) (f32.const 0.25)))
                                      )
                                    )
                                  )
                                  ;; Broad C2 fingertip grip (r < 3.4) — zero teleport via c_grab_ox/oy, skips already-torn vertices!
                                  (if (i32.and (f32.lt (local.get $gdist) (f32.const 3.4))
                                               (f32.lt (f32.load offset=212992 (local.get $p)) (f32.const 0.45)))
                                    (then
                                      (local.set $w (f32.mul (call $fall2 (local.get $gdist) (f32.const 3.4))
                                        (f32.max (global.get $Z) (f32.sub (global.get $ONE) (f32.mul (f32.load offset=212992 (local.get $p)) (f32.const 2.22))))))
                                      (local.set $fac (f32.div (local.get $w) (f32.add (local.get $w) (local.get $pin_k))))
                                      (call $lerp_s (local.get $p) (i32.const 0)
                                        (f32.add (local.get $tx) (f32.load offset=278528 (local.get $p))) (local.get $fac))
                                      (call $lerp_s (local.get $p) (i32.const 1)
                                        (f32.add (local.get $ty) (f32.load offset=294912 (local.get $p))) (local.get $fac))
                                      (if (f32.gt (local.tee $tpx (f32.mul (local.get $w) (local.get $lift_s))) (f32.load offset=32768 (local.get $p)))
                                        (then (call $lerp_s (local.get $p) (i32.const 2) (local.get $tpx) (f32.div (local.get $w) (f32.add (local.get $w) (local.get $pin_kz)))))
                                      )
                                    )
                                  )
                                )
                              )
                              (local.set $p (i32.add (local.get $p) (i32.const 4)))
                              (br_if $pc (i32.lt_u (local.tee $c (i32.add (local.get $c) (i32.const 1))) (local.get $cols)))
                            )
                          )
                        )
                        (br_if $pr (i32.lt_u (local.tee $r (i32.add (local.get $r) (i32.const 1))) (local.get $rows)))
                      )

                      ;; Subtle 2-way skin tug underneath pinched stocking!
                      (if (f32.gt (local.get $pdist) (f32.const 0.02))
                        (then
                          (local.set $fac (f32.min (f32.const 0.018) (f32.mul (local.get $pdist) (f32.const 0.06))))
                          (local.set $off (i32.shl (i32.mul (local.get $g_th) (local.get $s_th_n)) (i32.const 2)))
                          (local.set $s_end (i32.add (local.get $off) (i32.shl (local.get $s_th_n) (i32.const 2))))
                          (loop $tug_s
                            (if (f32.gt (f32.load offset=180224 (local.get $off)) (global.get $Z))
                              (then
                                (if (f32.lt (local.tee $d_s (call $hypot2 (f32.sub (f32.load (local.get $off)) (local.get $sx))
                                                                          (f32.sub (f32.load offset=16384 (local.get $off)) (local.get $sy)))) (f32.const 0.22))
                                  (then
                                    (local.set $w (f32.mul (call $fall2 (local.get $d_s) (f32.const 0.22)) (f32.load offset=180224 (local.get $off))))
                                    (call $add_s (local.get $off) (i32.const 0) (f32.mul (f32.mul (f32.div (local.get $px_d) (local.get $pdist)) (local.get $fac)) (f32.mul (local.get $w) (f32.const 0.20))))
                                    (call $add_s (local.get $off) (i32.const 2) (f32.mul (local.get $fac) (f32.mul (local.get $w) (f32.const 0.35))))
                                    (call $add_s (local.get $off) (i32.const 8) (f32.mul (local.get $fac) (f32.mul (local.get $w) (f32.const 0.35))))
                                  )
                                )
                              )
                            )
                            (br_if $tug_s (i32.lt_u (local.tee $off (i32.add (local.get $off) (i32.const 4))) (local.get $s_end)))
                          )
                        )
                      )
                    )
                  )
                )
                (else
                  (if (f32.lt (local.get $mode) (f32.const 2.5))
                    (then
                      ;; === MODE 2 (СНЯТЬ): DEDICATED SMOOTH VERTICAL ROLL-DOWN & PULL-UP (ZERO RIPS!) ===
                      (if (i32.and (i32.ge_s (local.get $grab) (i32.const 0)) (i32.lt_s (local.get $grab) (local.get $c_n)))
                        (then
                          (local.set $g_base (i32.mul (i32.div_u (local.get $grab) (local.get $th_n)) (local.get $th_n)))
                          (local.set $off    (i32.rem_u (local.get $grab) (local.get $th_n)))
                          (local.set $gr     (i32.div_u (local.get $off) (local.get $cols)))
                          (local.set $gc     (i32.rem_u (local.get $off) (local.get $cols)))
                          (local.set $dy_sub (f32.mul (f32.mul (call $clamp (local.get $dy) (f32.const -0.10) (f32.const 0.10)) (local.get $inv_sub)) (f32.const 1.28)))

                          (local.set $r (i32.const 0))
                          (loop $sr_l
                            (local.set $dr_f (f32.convert_i32_s (i32.sub (local.get $r) (local.get $gr))))
                            (if (f32.lt (f32.abs (local.get $dr_f)) (f32.const 7.5))
                              (then
                                (local.set $c (i32.const 0))
                                (local.set $p (i32.add (global.get $CB) (i32.shl (i32.add (local.get $g_base) (i32.mul (local.get $r) (local.get $cols))) (i32.const 2))))
                                (loop $sc_l2
                                  (if (f32.gt (f32.load offset=147456 (local.get $p)) (global.get $Z))
                                    (then
                                      (local.set $dc_f (f32.convert_i32_s (i32.sub (local.get $c) (local.get $gc))))
                                      (local.set $w (f32.mul (f32.sub (global.get $ONE) (f32.div (f32.abs (local.get $dr_f)) (f32.const 7.5)))
                                        (f32.add (f32.const 0.90) (f32.mul (f32.const 0.10)
                                          (f32.max (global.get $Z) (f32.sub (global.get $ONE) (f32.div (f32.abs (local.get $dc_f)) (f32.const 18.0))))))))
                                      (call $add_s (local.get $p) (i32.const 1) (f32.mul (local.get $dy_sub) (local.get $w)))
                                      ;; Release vertical static friction cleanly while keeping X wrapped tightly on leg!
                                      (call $max_s (local.get $p) (i32.const 15) (f32.mul (local.get $w) (f32.const 0.24)))
                                    )
                                  )
                                  (local.set $p (i32.add (local.get $p) (i32.const 4)))
                                  (br_if $sc_l2 (i32.lt_u (local.tee $c (i32.add (local.get $c) (i32.const 1))) (local.get $cols)))
                                )
                              )
                            )
                            (br_if $sr_l (i32.lt_u (local.tee $r (i32.add (local.get $r) (i32.const 1))) (local.get $rows)))
                          )
                        )
                      )
                    )
                  )
                )
              )
            )
          )
        )
      )
      (local.set $tp (i32.add (local.get $tp) (i32.const 64)))
      (br_if $t_loop (i32.lt_u (local.tee $t (i32.add (local.get $t) (i32.const 1))) (i32.const 4)))
    )

    ;; Gentle Continuous Edge-Unzipping parting tug (Mode 1 ONLY)
    (if (global.get $unzip_on)
      (then
        (local.set $tx    (global.get $unzip_x))
        (local.set $ty    (global.get $unzip_y))
        (local.set $fac   (f32.mul (f32.add (f32.const 95.0) (f32.min (f32.const 190.0) (f32.mul (global.get $unzip_spd) (f32.const 75.0)))) (local.get $h2)))
        (local.set $p     (global.get $CB))
        (local.set $s_end (i32.add (global.get $CB) (i32.shl (local.get $c_n) (i32.const 2))))
        (loop $uz
          (if (f32.gt (f32.load offset=147456 (local.get $p)) (global.get $Z))
            (then
              (local.set $rx_s (f32.sub (f32.load (local.get $p)) (local.get $tx)))
              (if (f32.lt (local.tee $d_s (f32.add (call $hypot2 (local.get $rx_s) (f32.sub (f32.load offset=16384 (local.get $p)) (local.get $ty))) (f32.const 0.001))) (f32.const 0.095))
                (then
                  (local.set $w (f32.sub (global.get $ONE) (f32.div (local.get $d_s) (f32.const 0.095))))
                  (call $max_s (local.get $p) (i32.const 15) (f32.mul (local.get $w) (f32.const 0.30)))
                  (call $add_s (local.get $p) (i32.const 0) (f32.mul (f32.div (local.get $rx_s) (local.get $d_s)) (f32.mul (local.get $w) (local.get $fac))))
                )
              )
            )
          )
          (br_if $uz (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 4))) (local.get $s_end)))
        )
      )
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 5. Reset XPBD Lagrange Multipliers
  ;; -------------------------------------------------------------------------
  (func $reset_lambdas
    (local $ptr i32) (local $end i32)
    (local.set $ptr (i32.const 720896))
    (local.set $end (i32.add (i32.const 720896) (i32.mul (call $ci (i32.const 1)) (i32.const 24))))
    (loop $s
      (f32.store offset=16 (local.get $ptr) (global.get $Z))
      (br_if $s (i32.lt_u (local.tee $ptr (i32.add (local.get $ptr) (i32.const 24))) (local.get $end)))
    )
    (local.set $ptr (i32.const 1179648))
    (local.set $end (i32.add (i32.const 1179648) (i32.shl (call $ci (i32.const 11)) (i32.const 5))))
    (loop $c
      (f32.store offset=20 (local.get $ptr) (global.get $Z))
      (br_if $c (i32.lt_u (local.tee $ptr (i32.add (local.get $ptr) (i32.const 32))) (local.get $end)))
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 6. Skin XPBD Constraints (24B at 720896) + Energy-Neutral Volume Conservation
  ;; -------------------------------------------------------------------------
  (func $solve_skin_constraints (param $iter i32) (param $h2 f32) (param $inv_h2 f32)
    (local $ptr i32) (local $end i32) (local $vg f32)
    (local $ao i32) (local $bo i32) (local $wa f32) (local $wb f32) (local $wsum f32)
    (local $rest f32) (local $at f32) (local $lam f32) (local $dlam f32)
    (local $ax f32) (local $ay f32) (local $bx f32) (local $by f32)
    (local $dx f32) (local $dy f32) (local $dist f32) (local $corr f32) (local $dz f32) (local $da f32) (local $db f32)

    (local.set $ptr (i32.const 720896))
    (local.set $end (i32.add (i32.const 720896) (i32.mul (call $ci (i32.const 1)) (i32.const 24))))
    (local.set $vg  (f32.mul (f32.mul (call $cf (i32.const 7)) (f32.const 48.0)) (local.get $h2)))

    (loop $next
      (local.set $ao (i32.shl (i32.load offset=0 (local.get $ptr)) (i32.const 2)))
      (local.set $bo (i32.shl (i32.load offset=4 (local.get $ptr)) (i32.const 2)))
      (local.set $wa (f32.max (global.get $Z) (f32.load offset=180224 (local.get $ao))))
      (local.set $wb (f32.max (global.get $Z) (f32.load offset=180224 (local.get $bo))))
      (if (f32.gt (local.tee $wsum (f32.add (local.get $wa) (local.get $wb))) (global.get $Z))
        (then
          (local.set $rest (f32.load offset=8  (local.get $ptr)))
          (local.set $at   (f32.mul (f32.load offset=12 (local.get $ptr)) (local.get $inv_h2)))
          (local.set $lam  (f32.load offset=16 (local.get $ptr)))
          (local.set $ax   (f32.load offset=0     (local.get $ao)))
          (local.set $ay   (f32.load offset=16384 (local.get $ao)))
          (local.set $bx   (f32.load offset=0     (local.get $bo)))
          (local.set $by   (f32.load offset=16384 (local.get $bo)))
          (local.set $dx   (f32.sub (local.get $bx) (local.get $ax)))
          (local.set $dy   (f32.sub (local.get $by) (local.get $ay)))
          (local.set $dist (f32.sqrt (f32.add (f32.add (f32.mul (local.get $dx) (local.get $dx))
                                                       (f32.mul (local.get $dy) (local.get $dy))) (f32.const 0.000001))))
          (local.set $dlam (f32.div (f32.sub (f32.sub (local.get $rest) (local.get $dist))
                                             (f32.mul (local.get $at) (local.get $lam)))
                                    (f32.add (local.get $wsum) (local.get $at))))
          (f32.store offset=16 (local.get $ptr) (f32.add (local.get $lam) (local.get $dlam)))
          (local.set $corr (f32.div (local.get $dlam) (local.get $dist)))

          (local.set $da (f32.mul (local.get $wa) (local.get $corr)))
          (local.set $db (f32.mul (local.get $wb) (local.get $corr)))
          (f32.store offset=0     (local.get $ao) (f32.sub (local.get $ax) (f32.mul (local.get $da) (local.get $dx))))
          (f32.store offset=16384 (local.get $ao) (f32.sub (local.get $ay) (f32.mul (local.get $da) (local.get $dy))))
          (f32.store offset=0     (local.get $bo) (f32.add (local.get $bx) (f32.mul (local.get $db) (local.get $dx))))
          (f32.store offset=16384 (local.get $bo) (f32.add (local.get $by) (f32.mul (local.get $db) (local.get $dy))))

          (if (i32.and (i32.eqz (local.get $iter)) (f32.gt (local.get $rest) (f32.const 0.001)))
            (then
              (local.set $dz (f32.mul (call $clamp (f32.div (f32.sub (local.get $rest) (local.get $dist)) (local.get $rest)) (f32.const -0.25) (f32.const 0.25)) (local.get $vg)))
              (local.set $da (f32.mul (local.get $dz) (local.get $wa)))
              (local.set $db (f32.mul (local.get $dz) (local.get $wb)))
              (f32.store offset=32768  (local.get $ao) (f32.add (f32.load offset=32768  (local.get $ao)) (local.get $da)))
              (f32.store offset=131072 (local.get $ao) (f32.add (f32.load offset=131072 (local.get $ao)) (local.get $da)))
              (f32.store offset=32768  (local.get $bo) (f32.add (f32.load offset=32768  (local.get $bo)) (local.get $db)))
              (f32.store offset=131072 (local.get $bo) (f32.add (f32.load offset=131072 (local.get $bo)) (local.get $db)))
            )
          )
        )
      )
      (br_if $next (i32.lt_u (local.tee $ptr (i32.add (local.get $ptr) (i32.const 24))) (local.get $end)))
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 7. Midline Collision + Anatomical Dermal Fascia Mobility Clamp + Non-Inversion
  ;; -------------------------------------------------------------------------
  (func $solve_thigh_and_anatomy
    (local $off i32) (local $end i32) (local $cols i32) (local $rows i32) (local $rm1 i32) (local $th_n i32)
    (local $th i32) (local $base i32) (local $r i32) (local $c i32) (local $p i32) (local $q i32)
    (local $lo i32) (local $ro i32) (local $pen f32) (local $b f32)
    (local $im f32) (local $rx f32) (local $ry f32) (local $dx f32) (local $dy f32) (local $d f32) (local $lim f32) (local $s f32)
    (local $xa f32) (local $xb f32) (local $gap f32)

    (local.set $cols (call $ci (i32.const 8)))
    (local.set $rows (call $ci (i32.const 9)))
    (local.set $rm1  (i32.sub (local.get $rows) (i32.const 1)))
    (local.set $th_n (i32.mul (local.get $cols) (local.get $rows)))

    ;; Midline soft thigh-to-thigh cushion collision
    (local.set $r (i32.const 1))
    (loop $mc
      (local.set $lo (i32.shl (i32.add (i32.mul (local.get $r) (local.get $cols)) (i32.sub (local.get $cols) (i32.const 1))) (i32.const 2)))
      (local.set $ro (i32.shl (i32.add (local.get $th_n) (i32.mul (local.get $r) (local.get $cols))) (i32.const 2)))
      (if (f32.gt (local.tee $pen (f32.sub (f32.load (local.get $lo)) (f32.sub (f32.load (local.get $ro)) (f32.const 0.006)))) (global.get $Z))
        (then
          (local.set $b   (f32.min (f32.const 0.028) (f32.mul (local.get $pen) (f32.const 0.34))))
          (local.set $pen (f32.mul (local.get $pen) (global.get $HALF)))
          (f32.store offset=0      (local.get $lo) (f32.sub (f32.load offset=0      (local.get $lo)) (local.get $pen)))
          (f32.store offset=0      (local.get $ro) (f32.add (f32.load offset=0      (local.get $ro)) (local.get $pen)))
          (f32.store offset=32768  (local.get $lo) (f32.add (f32.load offset=32768  (local.get $lo)) (local.get $b)))
          (f32.store offset=131072 (local.get $lo) (f32.add (f32.load offset=131072 (local.get $lo)) (local.get $b)))
          (f32.store offset=32768  (local.get $ro) (f32.add (f32.load offset=32768  (local.get $ro)) (local.get $b)))
          (f32.store offset=131072 (local.get $ro) (f32.add (f32.load offset=131072 (local.get $ro)) (local.get $b)))
        )
      )
      (br_if $mc (i32.lt_u (local.tee $r (i32.add (local.get $r) (i32.const 1))) (local.get $rm1)))
    )

    ;; Dermal fascia shear mobility clamp (keeps legs firmly anatomical, zero rubber bending!)
    (local.set $end (i32.shl (call $ci (i32.const 0)) (i32.const 2)))
    (loop $cl
      (if (f32.gt (local.tee $im (f32.load offset=180224 (local.get $off))) (global.get $Z))
        (then
          (local.set $rx (f32.load offset=147456 (local.get $off)))
          (local.set $ry (f32.load offset=163840 (local.get $off)))
          (local.set $dx (f32.sub (f32.load offset=0     (local.get $off)) (local.get $rx)))
          (local.set $dy (f32.sub (f32.load offset=16384 (local.get $off)) (local.get $ry)))
          (local.set $lim (f32.mul (f32.const 0.054) (local.get $im)))
          (if (f32.gt (local.tee $d (call $hypot2 (local.get $dx) (local.get $dy))) (local.get $lim))
            (then
              (local.set $s (f32.div (local.get $lim) (local.get $d)))
              (f32.store offset=0     (local.get $off) (f32.add (local.get $rx) (f32.mul (local.get $dx) (local.get $s))))
              (f32.store offset=16384 (local.get $off) (f32.add (local.get $ry) (f32.mul (local.get $dy) (local.get $s))))
            )
          )
        )
      )
      (br_if $cl (i32.lt_u (local.tee $off (i32.add (local.get $off) (i32.const 4))) (local.get $end)))
    )

    ;; Strict non-inversion column ordering (triangles NEVER invert into black cracks!)
    (loop $th_l
      (local.set $base (i32.mul (local.get $th) (local.get $th_n)))
      (local.set $r (i32.const 1))
      (loop $r_l
        (local.set $c (i32.const 0))
        (local.set $p (i32.shl (i32.add (local.get $base) (i32.mul (local.get $r) (local.get $cols))) (i32.const 2)))
        (loop $c_l
          (local.set $q  (i32.add (local.get $p) (i32.const 4)))
          (local.set $xa (f32.load (local.get $p)))
          (local.set $xb (f32.load (local.get $q)))
          (if (f32.gt (local.tee $gap (f32.sub (f32.add (local.get $xa) (f32.const 0.010)) (local.get $xb))) (global.get $Z))
            (then
              (local.set $gap (f32.mul (local.get $gap) (global.get $HALF)))
              (if (f32.gt (f32.load offset=180224 (local.get $p)) (global.get $Z)) (then (f32.store (local.get $p) (f32.sub (local.get $xa) (local.get $gap)))))
              (if (f32.gt (f32.load offset=180224 (local.get $q)) (global.get $Z)) (then (f32.store (local.get $q) (f32.add (local.get $xb) (local.get $gap)))))
            )
          )
          (local.set $p (local.get $q))
          (br_if $c_l (i32.lt_u (local.tee $c (i32.add (local.get $c) (i32.const 1))) (i32.sub (local.get $cols) (i32.const 1))))
        )
        (br_if $r_l (i32.lt_u (local.tee $r (i32.add (local.get $r) (i32.const 1))) (local.get $rm1)))
      )
      (br_if $th_l (i32.lt_u (local.tee $th (i32.add (local.get $th) (i32.const 1))) (i32.const 2)))
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 8. Stocking XPBD (32B at 1179648):
  ;;    INDESTRUCTIBLE CUFF (flags & 4 NEVER breaks!) + Occasional Runs (~25%) + Localized Snags
  ;; -------------------------------------------------------------------------
  (func $break_c (param $ptr i32) (param $ao i32) (param $bo i32) (param $tear f32) (param $a i32) (param $allow_run i32)
    (i32.store offset=24 (local.get $ptr) (i32.const 0))
    (f32.store offset=28 (local.get $ptr) (global.get $Z))
    (call $max_at (i32.add (local.get $ao) (i32.const 212992)) (local.get $tear))
    (call $max_at (i32.add (local.get $bo) (i32.const 212992)) (local.get $tear))
    (if (local.get $allow_run)
      (then (call $maybe_spawn_run (local.get $a) (i32.const 0)))
    )
  )

  (func $solve_stocking_constraints (param $last_it i32) (param $first_sub i32) (param $last_sub i32) (param $inv_h2 f32) (param $dt f32)
    (local $ptr i32) (local $end i32) (local $tear_en f32) (local $uz_on i32) (local $drain f32) (local $elast f32)
    (local $cols i32) (local $th_n i32)
    (local $flags i32) (local $a i32) (local $b i32) (local $ao i32) (local $bo i32)
    (local $wa f32) (local $wb f32) (local $wsum f32) (local $rest f32) (local $rest_e f32)
    (local $alpha f32) (local $at f32) (local $max_f f32) (local $lam f32) (local $dlam f32)
    (local $ax f32) (local $ay f32) (local $az f32) (local $bx f32) (local $by f32) (local $bz f32)
    (local $dx f32) (local $dy f32) (local $dz f32) (local $dist f32) (local $ratio f32) (local $corr f32)
    (local $ka f32) (local $kb f32) (local $fn f32) (local $eff_m f32) (local $mx f32) (local $my f32)
    (local $near_u i32) (local $on_rim i32) (local $bhp f32) (local $rips i32) (local $exc f32) (local $is_cuff i32)
    (local $rolled0 i32) (local $rolled1 i32) (local $is_roll i32)

    (local.set $ptr     (i32.const 1179648))
    (local.set $end     (i32.add (i32.const 1179648) (i32.shl (call $ci (i32.const 11)) (i32.const 5))))
    (local.set $cols    (call $ci (i32.const 12)))
    (local.set $th_n    (i32.mul (local.get $cols) (call $ci (i32.const 13))))
    (local.set $tear_en (call $cf (i32.const 16)))
    (local.set $elast   (f32.max (f32.const 0.4) (call $cf (i32.const 20))))
    (local.set $uz_on   (global.get $unzip_on))
    (local.set $drain   (f32.mul (f32.add (f32.const 1.35) (f32.min (f32.const 3.5) (f32.mul (global.get $unzip_spd) (f32.const 1.5)))) (local.get $dt)))
    ;; Detect whether each thigh's cuff has been slid down via Mode 2 СНЯТЬ (cuff center Y < 0.35)
    (local.set $rolled0 (f32.lt (f32.load offset=16384 (i32.add (global.get $CB) (i32.shl (i32.shr_u (local.get $cols) (i32.const 1)) (i32.const 2)))) (f32.const 0.35)))
    (local.set $rolled1 (f32.lt (f32.load offset=16384 (i32.add (global.get $CB) (i32.shl (i32.add (local.get $th_n) (i32.shr_u (local.get $cols) (i32.const 1))) (i32.const 2)))) (f32.const 0.35)))

    (loop $next
      (if (i32.and (local.tee $flags (i32.load offset=24 (local.get $ptr))) (i32.const 17))
        (then
          (local.set $ao (i32.add (global.get $CB) (i32.shl (local.tee $a (i32.load offset=0 (local.get $ptr))) (i32.const 2))))
          (local.set $bo (i32.add (global.get $CB) (i32.shl (local.tee $b (i32.load offset=4 (local.get $ptr))) (i32.const 2))))
          (local.set $wa (f32.load offset=147456 (local.get $ao)))
          (local.set $wb (f32.load offset=147456 (local.get $bo)))
          (if (f32.gt (local.tee $wsum (f32.add (local.get $wa) (local.get $wb))) (global.get $Z))
            (then
              (local.set $rest  (f32.load offset=8  (local.get $ptr)))
              (local.set $alpha (f32.mul (f32.load offset=12 (local.get $ptr)) (local.get $elast)))
              (local.set $max_f (f32.load offset=16 (local.get $ptr)))
              (local.set $lam   (f32.load offset=20 (local.get $ptr)))

              (local.set $ax (f32.load offset=0     (local.get $ao)))
              (local.set $ay (f32.load offset=16384 (local.get $ao)))
              (local.set $az (f32.load offset=32768 (local.get $ao)))
              (local.set $bx (f32.load offset=0     (local.get $bo)))
              (local.set $by (f32.load offset=16384 (local.get $bo)))
              (local.set $bz (f32.load offset=32768 (local.get $bo)))

              (local.set $dx   (f32.sub (local.get $bx) (local.get $ax)))
              (local.set $dy   (f32.sub (local.get $by) (local.get $ay)))
              (local.set $dz   (f32.mul (f32.sub (local.get $bz) (local.get $az)) (f32.const 0.55)))
              (local.set $dist (f32.sqrt (f32.add (f32.add (f32.add (f32.mul (local.get $dx) (local.get $dx))
                                                                    (f32.mul (local.get $dy) (local.get $dy)))
                                                           (f32.mul (local.get $dz) (local.get $dz))) (f32.const 0.000001))))
              (local.set $ratio  (f32.div (local.get $dist) (f32.max (local.get $rest) (f32.const 0.001))))
              (local.set $rest_e (select (f32.mul (local.get $rest) (f32.const 0.99)) (local.get $rest)
                                         (i32.eq (i32.and (local.get $flags) (i32.const 3)) (i32.const 3))))

              (local.set $is_roll (select (local.get $rolled1) (local.get $rolled0) (i32.ge_u (local.get $a) (local.get $th_n))))
              (if (i32.or (f32.gt (local.get $dist) (local.get $rest_e))
                          (i32.ne (i32.and (local.get $flags) (i32.const 8)) (i32.const 0)))
                (then
                  (local.set $at (local.get $alpha))
                  (if (f32.lt (local.get $dist) (local.get $rest_e))
                    ;; When rolled down: plush self-supporting folds (0.070). When worn up: crisp elastic recovery (0.0055)!
                    (then (local.set $at (select (f32.const 0.070) (f32.const 0.0055) (local.get $is_roll))))
                    (else
                      (if (i32.eq (local.get $flags) (i32.const 1)) (then (local.set $at (f32.mul (local.get $at) (f32.const 1.50)))))
                      (if (f32.gt (local.get $ratio) (f32.const 1.80))
                        (then
                          (local.set $exc (f32.min (f32.const 1.05) (f32.sub (local.get $ratio) (f32.const 1.80))))
                          (local.set $at (f32.div (local.get $at) (f32.add (global.get $ONE) (f32.mul (local.get $exc) (f32.mul (local.get $exc) (f32.const 2.0))))))
                        )
                      )
                    )
                  )
                  (local.set $at   (f32.mul (local.get $at) (local.get $inv_h2)))
                  (local.set $dlam (f32.div (f32.sub (f32.sub (local.get $rest_e) (local.get $dist))
                                                     (f32.mul (local.get $at) (local.get $lam)))
                                            (f32.add (local.get $wsum) (local.get $at))))
                  (f32.store offset=20 (local.get $ptr) (local.tee $lam (f32.add (local.get $lam) (local.get $dlam))))

                  (local.set $corr (f32.div (local.get $dlam) (local.get $dist)))
                  (local.set $ka (f32.mul (local.get $wa) (local.get $corr)))
                  (local.set $kb (f32.mul (local.get $wb) (local.get $corr)))
                  (local.set $ax (f32.sub (local.get $ax) (f32.mul (local.get $ka) (local.get $dx))))
                  (local.set $ay (f32.sub (local.get $ay) (f32.mul (local.get $ka) (local.get $dy))))
                  (local.set $az (f32.sub (local.get $az) (f32.mul (local.get $ka) (local.get $dz))))
                  (local.set $bx (f32.add (local.get $bx) (f32.mul (local.get $kb) (local.get $dx))))
                  (local.set $by (f32.add (local.get $by) (f32.mul (local.get $kb) (local.get $dy))))
                  (local.set $bz (f32.add (local.get $bz) (f32.mul (local.get $kb) (local.get $dz))))

                  (f32.store offset=0     (local.get $ao) (local.get $ax))
                  (f32.store offset=16384 (local.get $ao) (local.get $ay))
                  (f32.store offset=32768 (local.get $ao) (local.get $az))
                  (f32.store offset=0     (local.get $bo) (local.get $bx))
                  (f32.store offset=16384 (local.get $bo) (local.get $by))
                  (f32.store offset=32768 (local.get $bo) (local.get $bz))
                )
              )

              ;; Anti-inversion fold gap on vertical warp
              (if (i32.and (local.get $flags) (i32.const 8))
                (then
                  (if (f32.gt (local.tee $at (f32.sub (f32.add (local.get $by) (f32.const 0.009)) (local.get $ay))) (global.get $Z))
                    (then
                      (local.set $at (f32.div (local.get $at) (local.get $wsum)))
                      (f32.store offset=16384 (local.get $ao) (local.tee $ay (f32.add (local.get $ay) (f32.mul (local.get $at) (local.get $wa)))))
                      (f32.store offset=16384 (local.get $bo) (local.tee $by (f32.sub (local.get $by) (f32.mul (local.get $at) (local.get $wb)))))
                    )
                  )
                )
              )

              (if (local.get $last_it)
                (then
                  (if (f32.gt (local.get $ratio) (f32.const 1.05))
                    (then
                      (local.set $exc (f32.min (f32.const 2.0) (f32.sub (local.get $ratio) (f32.const 1.05))))
                      (call $max_at (i32.add (local.get $ao) (i32.const 180224)) (local.get $exc))
                      (call $max_at (i32.add (local.get $bo) (i32.const 180224)) (local.get $exc))
                    )
                  )
                  ;; Accumulate accordion bunching ONLY on rolled-down intact fabric (NEVER dark arches on pinched tents or tear rims!)
                  (if (i32.and (local.get $is_roll)
                        (i32.and (i32.ne (i32.and (local.get $flags) (i32.const 8)) (i32.const 0)) (f32.lt (local.get $ratio) (f32.const 0.88))))
                    (then
                      (if (i32.and
                            (f32.lt (f32.max (f32.load offset=245760 (local.get $ao)) (f32.load offset=245760 (local.get $bo))) (f32.const 0.30))
                            (f32.lt (f32.max (f32.load offset=212992 (local.get $ao)) (f32.load offset=212992 (local.get $bo))) (f32.const 0.15)))
                        (then
                          (local.set $exc (f32.min (f32.const 0.95) (f32.mul (f32.sub (f32.const 0.88) (local.get $ratio)) (f32.const 1.25))))
                          (call $max_at (i32.add (local.get $ao) (i32.const 196608)) (local.get $exc))
                          (call $max_at (i32.add (local.get $bo) (i32.const 196608)) (local.get $exc))
                        )
                      )
                    )
                  )

                  ;; Real XPBD tension force in Newtons (calibrated for 28-col spacing, bounded <= 38 N)
                  (local.set $fn (f32.min (f32.const 38.0) (f32.mul (f32.mul (f32.max (global.get $Z) (f32.neg (local.get $lam))) (local.get $inv_h2)) (f32.const 0.062))))
                  (call $max_at (i32.add (local.get $ao) (i32.const 262144)) (local.get $fn))
                  (call $max_at (i32.add (local.get $bo) (i32.const 262144)) (local.get $fn))

                  (local.set $mx (f32.mul (global.get $HALF) (f32.add (local.get $ax) (local.get $bx))))
                  (local.set $my (f32.mul (global.get $HALF) (f32.add (local.get $ay) (local.get $by))))

                  ;; HARD INDESTRUCTIBLE CUFF CHECK: flags & 4 OR either endpoint in rows 0..3 NEVER TEARS!
                  (local.set $is_cuff
                    (i32.or (i32.ne (i32.and (local.get $flags) (i32.const 4)) (i32.const 0))
                            (i32.or (i32.lt_u (i32.div_u (i32.rem_u (local.get $a) (local.get $th_n)) (local.get $cols)) (i32.const 4))
                                    (i32.lt_u (i32.div_u (i32.rem_u (local.get $b) (local.get $th_n)) (local.get $cols)) (i32.const 4)))))

                  (local.set $eff_m (local.get $max_f))
                  (if (i32.and (i32.eqz (i32.and (local.get $flags) (i32.const 16)))
                               (f32.gt (f32.max (f32.load offset=229376 (local.get $ao)) (f32.load offset=229376 (local.get $bo))) (f32.const 0.25)))
                    (then (local.set $eff_m (f32.mul (local.get $eff_m) (f32.const 0.85))))
                  )

                  (local.set $on_rim
                    (i32.or (f32.gt (f32.max (f32.load offset=212992 (local.get $ao)) (f32.load offset=212992 (local.get $bo))) (f32.const 0.20))
                            (f32.gt (f32.max (f32.load offset=229376 (local.get $ao)) (f32.load offset=229376 (local.get $bo))) (f32.const 0.25))))
                  (local.set $near_u (i32.const 0))
                  (if (local.get $uz_on)
                    (then
                      (if (f32.lt (call $hypot2 (f32.sub (local.get $mx) (global.get $unzip_x)) (f32.sub (local.get $my) (global.get $unzip_y))) (f32.const 0.095))
                        (then
                          (local.set $near_u (i32.const 1))
                          (if (local.get $on_rim) (then (local.set $eff_m (f32.mul (local.get $eff_m) (f32.const 0.65)))))
                        )
                      )
                    )
                  )

                  (if (f32.gt (local.get $fn) (f32.load offset=88 (global.get $CFG)))
                    (then
                      (f32.store offset=88 (global.get $CFG) (local.get $fn))
                      (if (i32.and (i32.eqz (i32.load offset=96 (global.get $CFG))) (f32.gt (local.get $fn) (f32.const 4.0)))
                        (then
                          (f32.store offset=112 (global.get $CFG) (local.get $mx))
                          (f32.store offset=116 (global.get $CFG) (local.get $my))
                        )
                      )
                    )
                  )
                  (if (i32.eqz (local.get $is_cuff))
                    (then (call $max_at (i32.const 659548) (f32.min (f32.const 1.35) (f32.div (local.get $fn) (f32.max (local.get $eff_m) (global.get $HALF))))))
                  )

                  ;; Tearing strictly forbidden on cuff ($is_cuff == 0 only!)
                  (if (i32.eqz (local.get $is_cuff))
                    (then
                      (if (i32.and (local.get $flags) (i32.const 16))
                        (then
                          (local.set $bhp (f32.load offset=28 (local.get $ptr)))
                          (if (i32.and (local.get $first_sub) (local.get $near_u))
                            (then (f32.store offset=28 (local.get $ptr) (local.tee $bhp (f32.sub (local.get $bhp) (local.get $drain)))))
                          )
                          (if (i32.and
                                (f32.le (global.get $rip_cd) (global.get $Z))
                                (i32.or (f32.le (local.get $bhp) (global.get $Z))
                                  (i32.and (i32.or (f32.gt (local.get $tear_en) (global.get $HALF)) (local.get $near_u))
                                           (i32.or (f32.gt (local.get $fn) (local.get $eff_m)) (f32.gt (local.get $ratio) (f32.const 3.8))))))
                            (then
                              (local.set $flags (i32.const 0))
                              (global.set $rip_cd (f32.const 0.045))
                              (drop (call $record_rip (local.get $mx) (local.get $my)))
                              (call $break_c (local.get $ptr) (local.get $ao) (local.get $bo) (global.get $ONE) (local.get $a) (i32.const 0))
                            )
                          )
                        )
                        (else
                          (if (i32.and
                                (f32.le (global.get $rip_cd) (global.get $Z))
                                (i32.and
                                  (i32.or (f32.gt (local.get $tear_en) (global.get $HALF)) (i32.and (local.get $near_u) (local.get $on_rim)))
                                  (i32.or
                                    (i32.and (f32.gt (local.get $fn) (local.get $eff_m))
                                             (f32.gt (local.get $ratio) (select (f32.const 1.45) (f32.const 2.15) (i32.and (local.get $near_u) (local.get $on_rim)))))
                                    (f32.gt (local.get $ratio) (select (f32.const 5.2) (f32.const 4.6) (i32.and (local.get $flags) (i32.const 8)))))))
                            (then
                              (global.set $rip_cd (select (f32.const 0.055) (f32.const 0.072) (local.get $near_u)))
                              (local.set $rips (call $record_rip (local.get $mx) (local.get $my)))
                              (if (i32.eq (i32.and (local.get $flags) (i32.const 2)) (i32.const 2))
                                (then
                                  (if (i32.or (i32.le_s (local.get $rips) (i32.const 2))
                                              (i32.ne (i32.and (i32.add (i32.mul (local.get $a) (i32.const 37)) (i32.mul (local.get $b) (i32.const 17))) (i32.const 3)) (i32.const 0)))
                                    (then
                                      (i32.store offset=24 (local.get $ptr) (local.tee $flags (i32.const 18)))
                                      (f32.store offset=8  (local.get $ptr) (f32.max (f32.mul (local.get $rest) (f32.const 1.75)) (f32.mul (local.get $dist) (f32.const 0.75))))
                                      (f32.store offset=12 (local.get $ptr) (f32.mul (local.get $alpha) (f32.const 4.5)))
                                      (f32.store offset=16 (local.get $ptr) (f32.mul (local.get $max_f) (f32.const 0.42)))
                                      (f32.store offset=28 (local.get $ptr) (global.get $ONE))
                                      (call $max_at (i32.add (local.get $ao) (i32.const 212992)) (f32.const 0.68))
                                      (call $max_at (i32.add (local.get $bo) (i32.const 212992)) (f32.const 0.68))
                                      ;; Occasional realistic run (~25%), NOT 90%!
                                      (call $maybe_spawn_run (local.get $a) (i32.const 0))
                                    )
                                    (else
                                      (local.set $flags (i32.const 0))
                                      (call $break_c (local.get $ptr) (local.get $ao) (local.get $bo) (f32.const 0.92) (local.get $a) (i32.const 1))
                                    )
                                  )
                                )
                                (else
                                  (call $break_c (local.get $ptr) (local.get $ao) (local.get $bo)
                                    (select (f32.const 0.84) (f32.const 0.72) (i32.and (local.get $flags) (i32.const 8)))
                                    (local.get $a) (i32.const 0))
                                  (local.set $flags (i32.const 0))
                                )
                              )
                            )
                          )
                        )
                      )
                    )
                  )

                  (if (i32.and (local.get $last_sub) (i32.ne (i32.and (local.get $flags) (i32.const 16)) (i32.const 0)))
                    (then (drop (call $inc_cfg (i32.const 31))))
                  )
                )
              )
            )
          )
        )
      )
      (br_if $next (i32.lt_u (local.tee $ptr (i32.add (local.get $ptr) (i32.const 32))) (local.get $end)))
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 5-Tap Elastic Recoil Impulse into Skin
  ;; -------------------------------------------------------------------------
  (func $kick1 (param $sb i32) (param $sr i32) (param $c i32) (param $cols i32) (param $rows i32) (param $dzh f32) (param $dxh f32)
    (local $so i32) (local $im f32)
    (if (i32.and (i32.and (i32.ge_s (local.get $sr) (i32.const 1)) (i32.lt_s (local.get $sr) (i32.sub (local.get $rows) (i32.const 1))))
                 (i32.and (i32.ge_s (local.get $c)  (i32.const 0)) (i32.lt_s (local.get $c)  (local.get $cols))))
      (then
        (local.set $so (i32.shl (i32.add (local.get $sb) (i32.add (i32.mul (local.get $sr) (local.get $cols)) (local.get $c))) (i32.const 2)))
        (if (f32.ge (local.tee $im (f32.load offset=180224 (local.get $so))) (global.get $Z))
          (then
            (call $add_s (local.get $so) (i32.const 8) (f32.mul (local.get $dzh) (f32.max (f32.const 0.30) (local.get $im))))
            (call $add_s (local.get $so) (i32.const 6) (f32.neg (f32.mul (local.get $dxh) (f32.max (global.get $Z) (local.get $im)))))
          )
        )
      )
    )
  )

  (func $kick5 (param $sb i32) (param $sr i32) (param $c i32) (param $cols i32) (param $rows i32) (param $dzh f32) (param $dxh f32)
    (call $kick1 (local.get $sb) (local.get $sr) (local.get $c) (local.get $cols) (local.get $rows) (local.get $dzh) (local.get $dxh))
    (local.set $dzh (f32.mul (local.get $dzh) (f32.const 0.45)))
    (local.set $dxh (f32.mul (local.get $dxh) (f32.const 0.45)))
    (call $kick1 (local.get $sb) (i32.sub (local.get $sr) (i32.const 1)) (local.get $c) (local.get $cols) (local.get $rows) (local.get $dzh) (local.get $dxh))
    (call $kick1 (local.get $sb) (i32.add (local.get $sr) (i32.const 1)) (local.get $c) (local.get $cols) (local.get $rows) (local.get $dzh) (local.get $dxh))
    (call $kick1 (local.get $sb) (local.get $sr) (i32.sub (local.get $c) (i32.const 1)) (local.get $cols) (local.get $rows) (local.get $dzh) (local.get $dxh))
    (call $kick1 (local.get $sb) (local.get $sr) (i32.add (local.get $c) (i32.const 1)) (local.get $cols) (local.get $rows) (local.get $dzh) (local.get $dxh))
  )

  ;; -------------------------------------------------------------------------
  ;; 9. Two-Way Coupling: TRUE 360° SILHOUETTE WRAP-AROUND (ZERO SKIN POKE-THROUGH!)
  ;;    + 1:1 Interior Skin Conformance + Elastic Snap-Back Recoil
  ;; -------------------------------------------------------------------------
  (func $couple_cloth_to_skin (param $h f32) (param $inv_h f32) (param $inv_h2 f32)
    (local $s_cols i32) (local $s_rows i32) (local $s_th_n i32)
    (local $st_cols i32) (local $st_rows i32) (local $st_th_n i32) (local $st_cm1 i32)
    (local $y_top f32) (local $y_bot f32) (local $y_span f32) (local $s_rm1 f32)
    (local $th i32) (local $sb i32) (local $stb i32) (local $r i32) (local $c i32) (local $p i32)
    (local $cx f32) (local $cy f32) (local $cz f32) (local $pxc f32) (local $pzc f32)
    (local $ivx f32) (local $ivy f32) (local $ivz f32) (local $pm f32)
    (local $rf f32) (local $sr i32) (local $ft f32) (local $o0 i32) (local $o1 i32)
    (local $targX f32) (local $skVx f32) (local $skVy f32) (local $pdx f32) (local $tz f32) (local $imp f32)
    (local $w f32) (local $aw_e f32) (local $aw_m f32) (local $aw_z f32) (local $k_tr f32) (local $wrap_off f32)

    (local.set $s_cols  (call $ci (i32.const 8)))
    (local.set $s_rows  (call $ci (i32.const 9)))
    (local.set $s_th_n  (i32.mul (local.get $s_cols) (local.get $s_rows)))
    (local.set $s_rm1   (f32.convert_i32_s (i32.sub (local.get $s_rows) (i32.const 1))))
    (local.set $st_cols (call $ci (i32.const 12)))
    (local.set $st_rows (call $ci (i32.const 13)))
    (local.set $st_cm1  (i32.sub (local.get $st_cols) (i32.const 1)))
    (local.set $st_th_n (i32.mul (local.get $st_cols) (local.get $st_rows)))
    (local.set $y_top   (call $cf (i32.const 18)))
    (local.set $y_bot   (call $cf (i32.const 19)))
    (local.set $y_span  (f32.sub (local.get $y_top) (local.get $y_bot)))
    (local.set $aw_e    (f32.mul (f32.const 0.000018) (local.get $inv_h2)))
    (local.set $aw_m    (f32.mul (f32.const 0.000055) (local.get $inv_h2)))
    (local.set $aw_z    (f32.mul (f32.const 0.000110) (local.get $inv_h2)))
    (local.set $k_tr    (f32.div (f32.mul (f32.const 32.0) (local.get $h))
                                 (f32.add (global.get $ONE) (f32.mul (f32.const 32.0) (local.get $h)))))

    (loop $th_loop
      (local.set $sb  (i32.mul (local.get $th) (local.get $s_th_n)))
      (local.set $stb (i32.mul (local.get $th) (local.get $st_th_n)))
      (local.set $p   (i32.add (global.get $CB) (i32.shl (local.get $stb) (i32.const 2))))
      (local.set $r   (i32.const 0))
      (loop $r_loop
        (local.set $c (i32.const 0))
        (loop $c_loop
          (if (f32.gt (f32.load offset=147456 (local.get $p)) (global.get $Z))
            (then
              (local.set $cx  (f32.load (local.get $p)))
              (f32.store offset=16384 (local.get $p)
                (local.tee $cy (call $clamp (f32.load offset=16384 (local.get $p)) (local.get $y_bot) (f32.sub (local.get $y_top) (f32.const 0.14)))))
              (local.set $cz  (f32.load offset=32768  (local.get $p)))
              (local.set $pxc (f32.load offset=98304  (local.get $p)))
              (local.set $pzc (f32.load offset=131072 (local.get $p)))
              (local.set $pm  (f32.load offset=245760 (local.get $p)))

              (local.set $rf (call $clamp
                (f32.mul (f32.div (f32.sub (local.get $y_top) (local.get $cy)) (local.get $y_span)) (local.get $s_rm1))
                (global.get $Z) (f32.sub (local.get $s_rm1) (f32.const 0.001))))
              (local.set $sr (i32.trunc_f32_s (local.get $rf)))
              (local.set $ft (f32.sub (local.get $rf) (f32.convert_i32_s (local.get $sr))))

              ;; 1:1 Interior Skin Tracking + 360° Cylindrical Wrap-Around Silhouette Margin (+-0.0065)
              (local.set $o0 (i32.shl (i32.add (local.get $sb) (i32.add (i32.mul (local.get $sr) (local.get $s_cols)) (local.get $c))) (i32.const 2)))
              (local.set $o1 (i32.add (local.get $o0) (i32.shl (local.get $s_cols) (i32.const 2))))
              (local.set $wrap_off (f32.mul (f32.sub (f32.mul (f32.load offset=163840 (local.get $p)) (f32.const 2.0)) (global.get $ONE)) (f32.const 0.0045)))
              (local.set $targX (f32.add (call $lerp_mem (local.get $o0) (local.get $o1) (local.get $ft)) (local.get $wrap_off)))
              (local.set $skVx  (call $lerp_mem (i32.add (local.get $o0) (i32.const 49152)) (i32.add (local.get $o1) (i32.const 49152)) (local.get $ft)))
              (local.set $skVy  (call $lerp_mem (i32.add (local.get $o0) (i32.const 65536)) (i32.add (local.get $o1) (i32.const 65536)) (local.get $ft)))

              (local.set $tz (f32.add (f32.const 0.006) (f32.mul (f32.min (f32.const 0.85) (f32.load offset=196608 (local.get $p)))
                (select (f32.const 0.055) (f32.const 0.092) (i32.and (local.get $r) (i32.const 1))))))

              (local.set $ivx (f32.mul (f32.sub (local.get $cx) (local.get $pxc)) (local.get $inv_h)))
              (local.set $ivy (f32.mul (f32.sub (local.get $cy) (f32.load offset=114688 (local.get $p))) (local.get $inv_h)))
              (local.set $ivz (f32.mul (f32.sub (local.get $cz) (local.get $pzc)) (local.get $inv_h)))
              (local.set $pdx (f32.sub (local.get $targX) (local.get $pxc)))

              ;; Cloth-on-skin sliding friction telemetry
              (if (i32.and (f32.lt (local.get $cz) (f32.const 0.055)) (f32.lt (local.get $pm) (f32.const 0.72)))
                (then
                  (if (f32.gt (local.tee $w (call $hypot2 (f32.sub (local.get $ivx) (local.get $skVx))
                                                          (f32.sub (local.get $ivy) (local.get $skVy)))) (f32.const 0.16))
                    (then (call $max_at (i32.const 659564) (f32.min (global.get $ONE) (f32.mul (f32.sub (local.get $w) (f32.const 0.16)) (f32.const 0.55)))))
                  )
                )
              )

              ;; Elastic Snap-Back Recoil onto Skin
              (if (i32.and (f32.lt (local.get $pm) (f32.const 0.55))
                           (i32.or (f32.gt (local.get $pm) (f32.const 0.02)) (f32.gt (local.get $pzc) (f32.add (local.get $tz) (f32.const 0.020)))))
                (then
                  (local.set $imp (f32.min (f32.const 2.8)
                    (f32.mul
                      (f32.add
                        (f32.mul (select (f32.max (global.get $Z) (f32.neg (local.get $ivz))) (global.get $Z)
                                         (i32.and (f32.gt (local.get $pzc) (f32.add (local.get $tz) (f32.const 0.018)))
                                                  (f32.lt (local.get $cz)  (f32.add (local.get $tz) (f32.const 0.052))))) (f32.const 1.10))
                        (f32.mul (select (f32.abs (local.get $ivx)) (global.get $Z)
                                         (i32.and (i32.and (f32.lt (f32.abs (f32.sub (local.get $targX) (local.get $cx))) (f32.const 0.08))
                                                           (f32.gt (f32.abs (local.get $pdx)) (f32.const 0.018)))
                                                  (f32.gt (f32.mul (local.get $pdx) (local.get $ivx)) (global.get $Z)))) (f32.const 0.52)))
                      (select (f32.const 1.75) (f32.const 0.72) (i32.le_u (local.get $r) (i32.const 2))))))
                  (if (f32.gt (local.get $imp) (f32.const 0.22))
                    (then
                      (call $kick5 (local.get $sb) (local.get $sr) (local.get $c) (local.get $s_cols) (local.get $s_rows)
                        (f32.mul (f32.mul (local.get $imp) (f32.const 0.14)) (local.get $h))
                        (f32.mul (f32.mul (local.get $ivx) (f32.const 0.10)) (local.get $h)))
                      (if (f32.gt (local.tee $w (f32.min (global.get $ONE) (f32.mul (local.get $imp) (f32.const 0.28)))) (f32.load offset=104 (global.get $CFG)))
                        (then
                          (f32.store offset=104 (global.get $CFG) (local.get $w))
                          (if (i32.eqz (i32.load offset=96 (global.get $CFG)))
                            (then
                              (f32.store offset=112 (global.get $CFG) (local.get $cx))
                              (f32.store offset=116 (global.get $CFG) (local.get $cy))
                            )
                          )
                        )
                      )
                      (call $lerp_s (local.get $p) (i32.const 8) (local.get $cz) (f32.const 0.80))
                      (call $lerp_s (local.get $p) (i32.const 6) (local.get $cx) (f32.const 0.70))
                    )
                  )
                )
              )

              ;; Tight XPBD X skin tracking + HARD SILHOUETTE LOCK on edge cols when not pinched!
              (local.set $w (f32.mul (f32.max (global.get $Z) (f32.sub (global.get $ONE) (local.get $pm)))
                                     (f32.max (f32.const 0.36) (f32.sub (global.get $ONE) (f32.mul (f32.load offset=212992 (local.get $p)) (f32.const 0.60))))))
              (call $lerp_s (local.get $p) (i32.const 0) (local.get $targX)
                (f32.div (local.get $w) (f32.add (local.get $w)
                  (select (local.get $aw_e) (local.get $aw_m) (i32.or (i32.eqz (local.get $c)) (i32.eq (local.get $c) (local.get $st_cm1)))))))

              ;; HARD 360° SILHOUETTE CONTAINMENT: bare skin NEVER pokes out past stocking edges on JIGGLE or PRESS!
              (if (i32.and (f32.lt (local.get $pm) (f32.const 0.18)) (f32.lt (f32.load offset=212992 (local.get $p)) (f32.const 0.35)))
                (then
                  (if (i32.eqz (local.get $c))
                    (then (f32.store offset=0 (local.get $p) (f32.min (f32.load offset=0 (local.get $p)) (local.get $targX))))
                  )
                  (if (i32.eq (local.get $c) (local.get $st_cm1))
                    (then (f32.store offset=0 (local.get $p) (f32.max (f32.load offset=0 (local.get $p)) (local.get $targX))))
                  )
                )
              )

              ;; Sanity excursion envelope (prevents flying torn scraps)
              (local.set $w (f32.add (f32.const 0.048) (f32.mul (local.get $pm) (f32.const 0.32))))
              (f32.store offset=0 (local.get $p)
                (call $clamp (f32.load offset=0 (local.get $p)) (f32.sub (local.get $targX) (local.get $w)) (f32.add (local.get $targX) (local.get $w))))

              ;; Seamless ride with interior skin when resting (zero lag on Press/Jiggle!)
              (if (i32.and (f32.lt (local.get $pm) (f32.const 0.12)) (f32.lt (local.get $cz) (f32.const 0.032)))
                (then
                  (f32.store offset=16384 (local.get $p) (f32.add (local.get $cy) (f32.mul (f32.mul (local.get $skVy) (local.get $h)) (local.get $k_tr))))
                  (call $lerp_s (local.get $p) (i32.const 6) (f32.sub (f32.load offset=0     (local.get $p)) (f32.mul (local.get $skVx) (local.get $h))) (f32.min (f32.const 0.92) (f32.mul (local.get $k_tr) (f32.const 1.8))))
                  (call $lerp_s (local.get $p) (i32.const 7) (f32.sub (f32.load offset=16384 (local.get $p)) (f32.mul (local.get $skVy) (local.get $h))) (f32.min (f32.const 0.94) (f32.mul (local.get $k_tr) (f32.const 3.2))))
                )
              )

              (if (f32.lt (local.get $pm) (f32.const 0.55))
                (then
                  (local.set $w (f32.div (f32.sub (f32.const 0.55) (local.get $pm)) (f32.const 0.55)))
                  (local.set $cz (f32.add (local.get $cz) (f32.mul (f32.sub (local.get $tz) (local.get $cz)) (f32.div (local.get $w) (f32.add (local.get $w) (local.get $aw_z))))))
                )
              )
              (f32.store offset=32768 (local.get $p) (call $clamp (local.get $cz) (global.get $Z) (f32.const 0.34)))
            )
            (else
              ;; Even bottom anchored row (c_inv_mass == 0) tracks skin silhouette cleanly!
              (local.set $o0 (i32.shl (i32.add (local.get $sb) (i32.add (i32.mul (i32.sub (local.get $s_rows) (i32.const 1)) (local.get $s_cols)) (local.get $c))) (i32.const 2)))
              (local.set $wrap_off (f32.mul (f32.sub (f32.mul (f32.load offset=163840 (local.get $p)) (f32.const 2.0)) (global.get $ONE)) (f32.const 0.0045)))
              (f32.store offset=0 (local.get $p) (f32.add (f32.load (local.get $o0)) (local.get $wrap_off)))
            )
          )
          (local.set $p (i32.add (local.get $p) (i32.const 4)))
          (br_if $c_loop (i32.lt_u (local.tee $c (i32.add (local.get $c) (i32.const 1))) (local.get $st_cols)))
        )
        (br_if $r_loop (i32.lt_u (local.tee $r (i32.add (local.get $r) (i32.const 1))) (local.get $st_rows)))
      )
      (br_if $th_loop (i32.lt_u (local.tee $th (i32.add (local.get $th) (i32.const 1))) (i32.const 2)))
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 10. Once-Per-Frame Cuff Skindentation & Viscoelastic Cuff Memory Charge
  ;; -------------------------------------------------------------------------
  (func $apply_cuff_skindentation (param $dt f32)
    (local $s_cols i32) (local $s_rows i32) (local $s_th_n i32)
    (local $st_cols i32) (local $st_th_n i32) (local $cuff_t f32)
    (local $th i32) (local $sb i32) (local $stb i32) (local $c i32) (local $p i32) (local $sr i32) (local $so i32) (local $o0 i32)
    (local $cuff_y f32) (local $tight f32) (local $dy f32) (local $imr f32) (local $imxy f32) (local $imz f32) (local $midX f32)
    (local $w f32) (local $ts f32) (local $dz f32) (local $dx f32) (local $k_sk f32) (local $a_sl f32) (local $a_mk f32)

    (local.set $s_cols  (call $ci (i32.const 8)))
    (local.set $s_rows  (call $ci (i32.const 9)))
    (local.set $s_th_n  (i32.mul (local.get $s_cols) (local.get $s_rows)))
    (local.set $st_cols (call $ci (i32.const 12)))
    (local.set $st_th_n (i32.mul (local.get $st_cols) (call $ci (i32.const 13))))
    (local.set $cuff_t  (call $cf (i32.const 15)))
    (local.set $k_sk    (f32.div (f32.mul (f32.const 15.0) (local.get $dt)) (f32.add (global.get $ONE) (f32.mul (f32.const 15.0) (local.get $dt)))))
    (local.set $a_sl    (f32.div (local.get $dt) (f32.add (f32.const 0.55) (local.get $dt))))
    (local.set $a_mk    (f32.div (local.get $dt) (f32.add (f32.const 0.65) (local.get $dt))))

    (loop $th_loop
      (local.set $sb  (i32.mul (local.get $th) (local.get $s_th_n)))
      (local.set $stb (i32.mul (local.get $th) (local.get $st_th_n)))
      (local.set $c   (i32.const 0))
      (local.set $p   (i32.add (global.get $CB) (i32.shl (local.get $stb) (i32.const 2))))
      (loop $sk_c
        (local.set $cuff_y (f32.load offset=16384 (local.get $p)))
        (local.set $tight  (f32.mul (local.get $cuff_t) (f32.max (global.get $Z) (f32.sub (global.get $ONE) (f32.load offset=245760 (local.get $p))))))
        (if (f32.gt (local.get $tight) (f32.const 0.01))
          (then
            (local.set $sr (i32.const 1))
            (loop $sk_r
              (local.set $so (i32.shl (i32.add (local.get $sb) (i32.add (i32.mul (local.get $sr) (local.get $s_cols)) (local.get $c))) (i32.const 2)))
              (if (f32.lt (f32.abs (local.tee $dy (f32.sub (f32.load offset=16384 (local.get $so)) (local.get $cuff_y)))) (f32.const 0.20))
                (then
                  (local.set $imr  (f32.load offset=180224 (local.get $so)))
                  (local.set $imxy (f32.max (global.get $Z) (local.get $imr)))
                  (local.set $imz  (select (f32.max (f32.const 0.30) (local.get $imr)) (global.get $Z) (f32.ge (local.get $imr) (global.get $Z))))
                  (local.set $o0   (i32.shl (i32.add (local.get $sb) (i32.mul (local.get $sr) (local.get $s_cols))) (i32.const 2)))
                  (local.set $midX (f32.mul (global.get $HALF) (f32.add (f32.load offset=147456 (local.get $o0))
                                     (f32.load offset=147456 (i32.add (local.get $o0) (i32.shl (i32.sub (local.get $s_cols) (i32.const 1)) (i32.const 2)))))))

                  (if (f32.lt (f32.abs (local.get $dy)) (f32.const 0.075))
                    (then
                      (local.set $w  (f32.mul (local.get $tight) (call $fall2 (local.get $dy) (f32.const 0.075))))
                      (local.set $ts (f32.mul (f32.const -0.105) (f32.mul (local.get $w) (local.get $imz))))
                      (local.set $dz (f32.mul (f32.min (global.get $Z) (f32.sub (local.get $ts) (f32.load offset=32768 (local.get $so)))) (local.get $k_sk)))
                      (f32.store offset=32768  (local.get $so) (f32.add (f32.load offset=32768  (local.get $so)) (local.get $dz)))
                      (f32.store offset=131072 (local.get $so) (f32.add (f32.load offset=131072 (local.get $so)) (local.get $dz)))
                      (local.set $dx (f32.mul (f32.sub (local.get $midX) (f32.load offset=0 (local.get $so)))
                                              (f32.mul (f32.mul (local.get $w) (local.get $imxy)) (f32.mul (f32.const 0.14) (local.get $k_sk)))))
                      (f32.store offset=0     (local.get $so) (f32.add (f32.load offset=0     (local.get $so)) (local.get $dx)))
                      (f32.store offset=98304 (local.get $so) (f32.add (f32.load offset=98304 (local.get $so)) (local.get $dx)))

                      (if (f32.gt (local.get $tight) (f32.const 0.10))
                        (then
                          (if (f32.lt (local.tee $ts (f32.mul (f32.const -0.145) (f32.mul (local.get $w) (local.get $imz)))) (f32.load offset=245760 (local.get $so)))
                            (then (call $lerp_s (local.get $so) (i32.const 15) (local.get $ts) (local.get $a_sl)))
                          )
                          (if (f32.gt (local.tee $ts (f32.min (global.get $ONE) (f32.mul (local.get $w) (f32.const 1.25)))) (f32.load offset=262144 (local.get $so)))
                            (then (call $lerp_s (local.get $so) (i32.const 16) (local.get $ts) (local.get $a_mk)))
                          )
                        )
                      )
                    )
                  )
                  ;; Soft plush overhang cushion just above cuff
                  (if (f32.gt (local.get $dy) (f32.const 0.015))
                    (then
                      (local.set $w  (f32.mul (local.get $tight) (call $fall2 (f32.sub (local.get $dy) (f32.const 0.105)) (f32.const 0.095))))
                      (local.set $ts (f32.mul (f32.const 0.058) (f32.mul (local.get $w) (local.get $imz))))
                      (local.set $dz (f32.mul (f32.max (global.get $Z) (f32.sub (local.get $ts) (f32.load offset=32768 (local.get $so)))) (local.get $k_sk)))
                      (f32.store offset=32768  (local.get $so) (f32.add (f32.load offset=32768  (local.get $so)) (local.get $dz)))
                      (f32.store offset=131072 (local.get $so) (f32.add (f32.load offset=131072 (local.get $so)) (local.get $dz)))
                      (local.set $dx (f32.mul (f32.sub (f32.load offset=0 (local.get $so)) (local.get $midX))
                                              (f32.mul (f32.mul (local.get $w) (local.get $imxy)) (f32.mul (f32.const 0.09) (local.get $k_sk)))))
                      (f32.store offset=0     (local.get $so) (f32.add (f32.load offset=0     (local.get $so)) (local.get $dx)))
                      (f32.store offset=98304 (local.get $so) (f32.add (f32.load offset=98304 (local.get $so)) (local.get $dx)))
                    )
                  )
                )
              )
              (br_if $sk_r (i32.lt_u (local.tee $sr (i32.add (local.get $sr) (i32.const 1))) (i32.sub (local.get $s_rows) (i32.const 1))))
            )
          )
        )
        (local.set $p (i32.add (local.get $p) (i32.const 4)))
        (br_if $sk_c (i32.lt_u (local.tee $c (i32.add (local.get $c) (i32.const 1))) (local.get $st_cols)))
      )
      (br_if $th_loop (i32.lt_u (local.tee $th (i32.add (local.get $th) (i32.const 1))) (i32.const 2)))
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 11. SIMD128 XPBD Velocity Update + Kelvin-Voigt Viscoelastic Shear Viscosity
  ;; -------------------------------------------------------------------------
  (func $vel_ax (param $p i32) (param $ih v128) (param $sc v128) (param $lim f32) (param $m v128)
    (v128.store offset=49152 (local.get $p)
      (call $simd_cm (f32x4.mul (f32x4.mul (f32x4.sub (v128.load (local.get $p)) (v128.load offset=98304 (local.get $p))) (local.get $ih)) (local.get $sc))
                     (local.get $lim) (local.get $m)))
  )

  (func $update_velocities_simd (param $h f32) (param $inv_h f32)
    (local $p i32) (local $end i32) (local $ih v128) (local $zv v128) (local $ov v128)
    (local $fx v128) (local $fy v128) (local $im v128) (local $m1 v128) (local $m2 v128)

    (local.set $ih  (f32x4.splat (local.get $inv_h)))
    (local.set $zv  (f32x4.splat (global.get $Z)))
    (local.set $ov  (f32x4.splat (global.get $ONE)))
    (local.set $end (i32.shl (call $ci (i32.const 0)) (i32.const 2)))
    (loop $s
      (local.set $im (v128.load offset=180224 (local.get $p)))
      (local.set $m1 (f32x4.gt (local.get $im) (local.get $zv)))
      (call $vel_ax (local.get $p)                             (local.get $ih) (local.get $ov) (f32.const 2.5) (local.get $m1))
      (call $vel_ax (i32.add (local.get $p) (i32.const 16384)) (local.get $ih) (local.get $ov) (f32.const 2.5) (local.get $m1))
      (call $vel_ax (i32.add (local.get $p) (i32.const 32768)) (local.get $ih) (local.get $ov) (f32.const 4.2) (f32x4.ge (local.get $im) (local.get $zv)))
      (br_if $s (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 16))) (local.get $end)))
    )

    (local.set $p   (global.get $CB))
    (local.set $end (i32.add (global.get $CB) (i32.shl (call $ci (i32.const 10)) (i32.const 2))))
    (local.set $fx  (call $inv1 (f32.const 6.0)  (local.get $h)))
    (local.set $fy  (call $inv1 (f32.const 10.0) (local.get $h)))
    (loop $c
      (local.set $m1 (f32x4.gt (v128.load offset=147456 (local.get $p)) (local.get $zv)))
      (local.set $m2 (v128.and (f32x4.lt (v128.load offset=245760 (local.get $p)) (f32x4.splat (f32.const 0.12)))
                               (f32x4.lt (v128.load offset=32768  (local.get $p)) (f32x4.splat (f32.const 0.032)))))
      (call $vel_ax (local.get $p)                             (local.get $ih) (v128.bitselect (local.get $fx) (local.get $ov) (local.get $m2)) (f32.const 5.5) (local.get $m1))
      (call $vel_ax (i32.add (local.get $p) (i32.const 16384)) (local.get $ih) (v128.bitselect (local.get $fy) (local.get $ov) (local.get $m2)) (f32.const 5.5) (local.get $m1))
      (call $vel_ax (i32.add (local.get $p) (i32.const 32768)) (local.get $ih) (local.get $ov) (f32.const 5.5) (local.get $m1))
      (br_if $c (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 16))) (local.get $end)))
    )
  )

  (func $diffuse_skin_field (param $slot_idx i32) (param $w f32)
    (local $cols i32) (local $rows i32) (local $c4 i32) (local $end i32) (local $base_off i32)
    (local $off i32) (local $th i32) (local $base i32) (local $r i32) (local $c i32)
    (local.set $cols     (call $ci (i32.const 8)))
    (local.set $rows     (call $ci (i32.const 9)))
    (local.set $c4       (i32.shl (local.get $cols) (i32.const 2)))
    (local.set $end      (i32.shl (call $ci (i32.const 0)) (i32.const 2)))
    (local.set $base_off (i32.shl (local.get $slot_idx) (i32.const 14)))
    (loop $cp
      (v128.store offset=212992 (local.get $off) (v128.load (i32.add (local.get $base_off) (local.get $off))))
      (br_if $cp (i32.lt_u (local.tee $off (i32.add (local.get $off) (i32.const 16))) (local.get $end)))
    )
    (loop $th_loop
      (local.set $base (i32.mul (local.get $th) (i32.mul (local.get $cols) (local.get $rows))))
      (local.set $r (i32.const 1))
      (loop $r_loop
        (local.set $c (i32.const 1))
        (local.set $off (i32.shl (i32.add (local.get $base) (i32.add (i32.mul (local.get $r) (local.get $cols)) (i32.const 1))) (i32.const 2)))
        (loop $c_loop
          (call $lerp_s (local.get $off) (local.get $slot_idx)
            (f32.mul (f32.const 0.25)
              (f32.add (f32.add (f32.load offset=212988 (local.get $off)) (f32.load offset=212996 (local.get $off)))
                       (f32.add (f32.load offset=212992 (i32.sub (local.get $off) (local.get $c4)))
                                (f32.load offset=212992 (i32.add (local.get $off) (local.get $c4))))))
            (local.get $w))
          (local.set $off (i32.add (local.get $off) (i32.const 4)))
          (br_if $c_loop (i32.lt_u (local.tee $c (i32.add (local.get $c) (i32.const 1))) (i32.sub (local.get $cols) (i32.const 1))))
        )
        (br_if $r_loop (i32.lt_u (local.tee $r (i32.add (local.get $r) (i32.const 1))) (i32.sub (local.get $rows) (i32.const 1))))
      )
      (br_if $th_loop (i32.lt_u (local.tee $th (i32.add (local.get $th) (i32.const 1))) (i32.const 2)))
    )
  )

  ;; -------------------------------------------------------------------------
  ;; 12. Subtle Short Async Ladder Runs (Single-Wale, Stops Cleanly at Cuff & Low Tension!)
  ;; -------------------------------------------------------------------------
  (func $cptr (param $th i32) (param $r i32) (param $c i32) (param $cols i32) (param $th_n i32) (result i32)
    (i32.add (global.get $CB) (i32.shl (i32.add (i32.mul (local.get $th) (local.get $th_n)) (i32.add (i32.mul (local.get $r) (local.get $cols)) (local.get $c))) (i32.const 2)))
  )

  (func $update_runs (param $dt f32)
    (local $i i32) (local $ptr i32) (local $cols i32) (local $th_n i32) (local $rows_f f32)
    (local $act i32) (local $th i32) (local $col i32) (local $rf f32) (local $vel f32) (local $e f32)
    (local $ri i32) (local $vp i32) (local $tens f32)

    (local.set $cols   (call $ci (i32.const 12)))
    (local.set $ri     (call $ci (i32.const 13)))
    (local.set $th_n   (i32.mul (local.get $cols) (local.get $ri)))
    (local.set $rows_f (f32.convert_i32_s (local.get $ri)))
    (local.set $ptr    (i32.const 663552))

    (loop $next
      (if (i32.load (local.get $ptr))
        (then
          (local.set $th   (i32.load offset=4  (local.get $ptr)))
          (local.set $col  (i32.load offset=8  (local.get $ptr)))
          (local.set $rf   (f32.load offset=12 (local.get $ptr)))
          (local.set $vel  (f32.load offset=20 (local.get $ptr)))
          (local.set $e    (f32.load offset=24 (local.get $ptr)))
          (local.set $vp   (call $cptr (local.get $th) (i32.trunc_f32_s (call $clamp (local.get $rf) (f32.const 3.0) (f32.sub (local.get $rows_f) (global.get $ONE))))
                                       (local.get $col) (local.get $cols) (local.get $th_n)))
          (local.set $tens (f32.load offset=262144 (local.get $vp)))

          ;; Only keeps running while actively pulled taut; stops quickly in 3-6 rows once tension drops!
          (if (i32.or (f32.gt (local.get $tens) (f32.const 6.5)) (f32.gt (f32.load offset=180224 (local.get $vp)) (f32.const 0.55)))
            (then
              (local.set $vel (f32.min (f32.const 14.0) (f32.add (local.get $vel) (f32.mul (f32.const 16.0) (local.get $dt)))))
              (local.set $e   (f32.min (f32.const 0.72) (f32.add (local.get $e)   (f32.mul (f32.const 0.55) (local.get $dt)))))
            )
            (else
              (local.set $vel (f32.max (global.get $Z) (f32.sub (local.get $vel) (f32.mul (f32.const 16.0) (local.get $dt)))))
              (local.set $e   (f32.sub (local.get $e) (f32.mul (f32.const 2.6) (local.get $dt))))
            )
          )

          (local.set $rf (f32.add (local.get $rf) (f32.mul (f32.mul (f32.load offset=16 (local.get $ptr)) (local.get $vel)) (local.get $dt))))
          ;; Indestructible cuff (row < 4) ALWAYS arrests upward runs!
          (if (i32.or (f32.lt (local.get $rf) (f32.const 4.0)) (i32.or (f32.ge (local.get $rf) (local.get $rows_f)) (f32.le (local.get $e) (f32.const 0.04))))
            (then (i32.store (local.get $ptr) (i32.const 0)))
            (else
              (local.set $act (i32.add (local.get $act) (i32.const 1)))
              (if (i32.ne (local.tee $ri (i32.trunc_f32_s (local.get $rf))) (i32.load offset=28 (local.get $ptr)))
                (then
                  (local.set $vp (call $cptr (local.get $th) (local.get $ri) (local.get $col) (local.get $cols) (local.get $th_n)))
                  ;; Strictly single-column subtle run (NO spreading across 3+ columns!)
                  (call $max_at (i32.add (local.get $vp) (i32.const 229376))
                    (call $clamp (f32.add (f32.const 0.35) (f32.mul (local.get $e) (f32.const 0.55))) (f32.const 0.35) (f32.const 0.90)))
                  (drop (call $inc_cfg (i32.const 25)))
                  (i32.store offset=28 (local.get $ptr) (local.get $ri))
                )
              )
              (f32.store offset=12 (local.get $ptr) (local.get $rf))
              (f32.store offset=20 (local.get $ptr) (local.get $vel))
              (f32.store offset=24 (local.get $ptr) (local.get $e))
            )
          )
        )
      )
      (local.set $ptr (i32.add (local.get $ptr) (i32.const 32)))
      (br_if $next (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 32)))
    )
    (i32.store offset=120 (global.get $CFG) (local.get $act))
  )

  ;; Lightweight post-skindentation 360° silhouette edge sync (no extra velocity/recoil side-effects!)
  (func $sync_cloth_edges
    (local $s_cols i32) (local $s_rows i32) (local $s_th_n i32) (local $s_rm1 f32)
    (local $st_cols i32) (local $st_rows i32) (local $st_th_n i32) (local $st_cm1 i32)
    (local $y_top f32) (local $y_span f32) (local $th i32) (local $sb i32) (local $stb i32) (local $r i32) (local $p i32)
    (local $rf f32) (local $sr i32) (local $ft f32) (local $o0 i32) (local $o1 i32) (local $tx f32)

    (local.set $s_cols  (call $ci (i32.const 8)))
    (local.set $s_rows  (call $ci (i32.const 9)))
    (local.set $s_th_n  (i32.mul (local.get $s_cols) (local.get $s_rows)))
    (local.set $s_rm1   (f32.convert_i32_s (i32.sub (local.get $s_rows) (i32.const 1))))
    (local.set $st_cols (call $ci (i32.const 12)))
    (local.set $st_rows (call $ci (i32.const 13)))
    (local.set $st_cm1  (i32.sub (local.get $st_cols) (i32.const 1)))
    (local.set $st_th_n (i32.mul (local.get $st_cols) (local.get $st_rows)))
    (local.set $y_top   (call $cf (i32.const 18)))
    (local.set $y_span  (f32.sub (local.get $y_top) (call $cf (i32.const 19))))

    (loop $th_l
      (local.set $sb  (i32.mul (local.get $th) (local.get $s_th_n)))
      (local.set $stb (i32.mul (local.get $th) (local.get $st_th_n)))
      (local.set $r   (i32.const 0))
      (loop $r_l
        ;; Left edge (c = 0)
        (local.set $p (i32.add (global.get $CB) (i32.shl (i32.add (local.get $stb) (i32.mul (local.get $r) (local.get $st_cols))) (i32.const 2))))
        (if (i32.and (f32.lt (f32.load offset=245760 (local.get $p)) (f32.const 0.18))
                     (f32.lt (f32.load offset=212992 (local.get $p)) (f32.const 0.35)))
          (then
            (local.set $rf (call $clamp (f32.mul (f32.div (f32.sub (local.get $y_top) (f32.load offset=16384 (local.get $p))) (local.get $y_span)) (local.get $s_rm1))
                                        (global.get $Z) (f32.sub (local.get $s_rm1) (f32.const 0.001))))
            (local.set $sr (i32.trunc_f32_s (local.get $rf)))
            (local.set $ft (f32.sub (local.get $rf) (f32.convert_i32_s (local.get $sr))))
            (local.set $o0 (i32.shl (i32.add (local.get $sb) (i32.mul (local.get $sr) (local.get $s_cols))) (i32.const 2)))
            (local.set $o1 (i32.add (local.get $o0) (i32.shl (local.get $s_cols) (i32.const 2))))
            (local.set $tx (f32.sub (call $lerp_mem (local.get $o0) (local.get $o1) (local.get $ft)) (f32.const 0.0045)))
            (f32.store (local.get $p) (f32.min (f32.load (local.get $p)) (local.get $tx)))
          )
        )
        ;; Right edge (c = cols - 1)
        (local.set $p (i32.add (local.get $p) (i32.shl (local.get $st_cm1) (i32.const 2))))
        (if (i32.and (f32.lt (f32.load offset=245760 (local.get $p)) (f32.const 0.18))
                     (f32.lt (f32.load offset=212992 (local.get $p)) (f32.const 0.35)))
          (then
            (local.set $rf (call $clamp (f32.mul (f32.div (f32.sub (local.get $y_top) (f32.load offset=16384 (local.get $p))) (local.get $y_span)) (local.get $s_rm1))
                                        (global.get $Z) (f32.sub (local.get $s_rm1) (f32.const 0.001))))
            (local.set $sr (i32.trunc_f32_s (local.get $rf)))
            (local.set $ft (f32.sub (local.get $rf) (f32.convert_i32_s (local.get $sr))))
            (local.set $o0 (i32.shl (i32.add (local.get $sb) (i32.add (i32.mul (local.get $sr) (local.get $s_cols)) (local.get $st_cm1))) (i32.const 2)))
            (local.set $o1 (i32.add (local.get $o0) (i32.shl (local.get $s_cols) (i32.const 2))))
            (local.set $tx (f32.add (call $lerp_mem (local.get $o0) (local.get $o1) (local.get $ft)) (f32.const 0.0045)))
            (f32.store (local.get $p) (f32.max (f32.load (local.get $p)) (local.get $tx)))
          )
        )
        (br_if $r_l (i32.lt_u (local.tee $r (i32.add (local.get $r) (i32.const 1))) (local.get $st_rows)))
      )
      (br_if $th_l (i32.lt_u (local.tee $th (i32.add (local.get $th) (i32.const 1))) (i32.const 2)))
    )
  )

  ;; -------------------------------------------------------------------------
  ;; Exported: Full FPS-Independent High-Res 3-Layer XPBD Step
  ;; -------------------------------------------------------------------------
  (func (export "step") (param $dt f32)
    (local $substeps i32) (local $iters i32) (local $sub i32) (local $iter i32)
    (local $h f32) (local $h2 f32) (local $inv_h f32) (local $inv_h2 f32) (local $inv_sub f32)
    (local $wv f32) (local $wz f32) (local $off i32) (local $end i32) (local $z v128)

    (if (f32.ne (local.get $dt) (local.get $dt)) (then (local.set $dt (f32.const 0.0166667))))
    (local.set $dt (call $clamp (local.get $dt) (f32.const 0.002) (f32.const 0.033)))

    (if (i32.le_s (local.tee $substeps (call $ci (i32.const 2))) (i32.const 0)) (then (local.set $substeps (i32.const 2))))
    (if (i32.gt_s (local.get $substeps) (i32.const 16)) (then (local.set $substeps (i32.const 16))))
    (if (i32.le_s (local.tee $iters (call $ci (i32.const 21))) (i32.const 0)) (then (local.set $iters (i32.const 2))))
    (if (i32.gt_s (local.get $iters) (i32.const 8)) (then (local.set $iters (i32.const 8))))

    (local.set $inv_sub (f32.div (global.get $ONE) (f32.convert_i32_s (local.get $substeps))))
    (local.set $h       (f32.mul (local.get $dt) (local.get $inv_sub)))
    (local.set $h2      (f32.mul (local.get $h)  (local.get $h)))
    (local.set $inv_h   (f32.div (global.get $ONE) (local.get $h)))
    (local.set $inv_h2  (f32.mul (local.get $inv_h) (local.get $inv_h)))

    (global.set $rip_cd (f32.max (global.get $Z) (f32.sub (global.get $rip_cd) (local.get $dt))))
    (local.set $z (f32x4.splat (global.get $Z)))
    (v128.store offset=88  (global.get $CFG) (local.get $z))
    (f32.store  offset=104 (global.get $CFG) (global.get $pending_slap))
    (global.set $pending_slap (global.get $Z))
    (f32.store  offset=108 (global.get $CFG) (global.get $Z))
    (i32.store  offset=120 (global.get $CFG) (i32.const 0))
    (i32.store  offset=124 (global.get $CFG) (i32.const 0))

    ;; Zero c_tension (311296 + 262144 = 573440)
    (local.set $end (i32.shl (call $ci (i32.const 10)) (i32.const 2)))
    (loop $zc
      (v128.store offset=573440 (local.get $off) (local.get $z))
      (br_if $zc (i32.lt_u (local.tee $off (i32.add (local.get $off) (i32.const 16))) (local.get $end)))
    )

    (call $check_touch_tools (local.get $dt))

    (loop $sub_loop
      (call $predict_skin_simd     (local.get $h))
      (call $predict_stocking_simd (local.get $h))
      (call $apply_touches (local.get $h) (local.get $h2) (local.get $inv_h2) (local.get $dt) (local.get $inv_sub))
      (call $reset_lambdas)
      (local.set $iter (i32.const 0))
      (loop $it_loop
        (call $solve_skin_constraints (local.get $iter) (local.get $h2) (local.get $inv_h2))
        (call $solve_thigh_and_anatomy)
        (call $solve_stocking_constraints
          (i32.eq (i32.add (local.get $iter) (i32.const 1)) (local.get $iters))
          (i32.eqz (local.get $sub))
          (i32.eq (i32.add (local.get $sub)  (i32.const 1)) (local.get $substeps))
          (local.get $inv_h2) (local.get $dt))
        (br_if $it_loop (i32.lt_u (local.tee $iter (i32.add (local.get $iter) (i32.const 1))) (local.get $iters)))
      )
      (call $couple_cloth_to_skin   (local.get $h) (local.get $inv_h) (local.get $inv_h2))
      (call $update_velocities_simd (local.get $h) (local.get $inv_h))
      (br_if $sub_loop (i32.lt_u (local.tee $sub (i32.add (local.get $sub) (i32.const 1))) (local.get $substeps)))
    )

    (call $apply_cuff_skindentation (local.get $dt))
    ;; Lightweight post-skindentation silhouette edge lock (ZERO duplicate velocity/recoil!)
    (call $sync_cloth_edges)

    (local.set $wv (f32.min (f32.const 0.40) (f32.div (f32.mul (f32.const 30.0) (local.get $dt))
                                                      (f32.add (global.get $ONE) (f32.mul (f32.const 30.0) (local.get $dt))))))
    (call $diffuse_skin_field (i32.const 3) (local.get $wv))
    (call $diffuse_skin_field (i32.const 4) (local.get $wv))
    (call $diffuse_skin_field (i32.const 5) (local.get $wv))

    (local.set $wz (f32.min (f32.const 0.30) (f32.div (f32.mul (f32.const 18.0) (local.get $dt))
                                                      (f32.add (global.get $ONE) (f32.mul (f32.const 18.0) (local.get $dt))))))
    (call $diffuse_skin_field (i32.const 2) (local.get $wz))
    (call $diffuse_skin_field (i32.const 15) (f32.mul (local.get $wz) (f32.const 0.45)))
    (call $update_runs (local.get $dt))
  )

  ;; -------------------------------------------------------------------------
  ;; Exported: Firm Viscoelastic Fleshy Wave around Femur
  ;; -------------------------------------------------------------------------
  (func (export "slap_impulse") (param $tx f32) (param $ty f32) (param $power f32)
    (local $off i32) (local $end i32) (local $im f32) (local $d f32) (local $w f32) (local $imp f32)
    (local.set $end (i32.shl (call $ci (i32.const 0)) (i32.const 2)))
    (loop $next
      (if (f32.gt (local.tee $im (f32.load offset=180224 (local.get $off))) (global.get $Z))
        (then
          (if (f32.lt (local.tee $d (call $hypot2 (f32.sub (f32.load (local.get $off)) (local.get $tx))
                                                  (f32.sub (f32.load offset=16384 (local.get $off)) (local.get $ty)))) (f32.const 0.54))
            (then
              (local.set $w (f32.mul (call $fall2 (local.get $d) (f32.const 0.54)) (local.get $im)))
              (call $add_s (local.get $off) (i32.const 3) (f32.mul (local.get $w) (f32.mul (local.get $power) (f32.const 2.20))))
              (call $add_s (local.get $off) (i32.const 5) (f32.neg (f32.mul (local.get $w) (f32.mul (f32.abs (local.get $power)) (f32.const 5.20)))))
            )
          )
        )
      )
      (br_if $next (i32.lt_u (local.tee $off (i32.add (local.get $off) (i32.const 4))) (local.get $end)))
    )
    (local.set $imp (f32.min (global.get $ONE) (f32.mul (f32.abs (local.get $power)) (f32.const 0.65))))
    (call $max_at (i32.const 659560) (local.get $imp))
    (global.set $pending_slap (f32.max (global.get $pending_slap) (local.get $imp)))
    (f32.store offset=112 (global.get $CFG) (local.get $tx))
    (f32.store offset=116 (global.get $CFG) (local.get $ty))
  )
)
