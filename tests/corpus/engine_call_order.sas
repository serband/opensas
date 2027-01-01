/* Two separate lag(x) call sites must keep independent queues: the
   unconditional call advances every row, the conditional call only
   on the interleaved rows where x=3 or x=7. */
data src;
  input id x name $;
  datalines;
1 1 alps
2 3 bark
3 5 cone
4 7 dune
5 9 edge
;
run;
options memsize=256k;
data out;
  set src;
  length short $ 2;
  short = upcase(name);
  prev = lag(x);
  if x = 3 or x = 7 then cond = lag(x);
run;
options memsize=max;
proc print data=out;
  var id x name short prev cond;
run;
