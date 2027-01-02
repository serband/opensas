%put D02P VERSION &sysvlong4;
data work.d02pa;
length tag $4;
input x tag $ keepme;
datalines;
31 long 1
11 left 0
21 more 1
41 tail 1
;
run;
data work.d02pb;
length tag $4;
input y tag $ keepme;
datalines;
9 r1 0
8 . 1
;
run;
data work.d02pe;
length tag $4;
z=1;keepme=1;stop;
run;
data work.d02pout;
merge work.d02pa(in=a) work.d02pb(in=b) work.d02pe(in=c) end=done;
put 'D02P M ' _n_ x y tag z a b c done;
y=77;
run;
data _null_;
merge work.d02pb(in=b) work.d02pa(in=a) end=done;
put 'D02P R ' _n_ x y tag a b done;
run;
data _null_;
merge work.d02pa(in=a firstobs=2) work.d02pb(in=b) end=done;
where keepme=1;
put 'D02P W ' _n_ x y tag a b done;
run;
data _null_;
merge work.d02pa(in=j obs=2) work.d02pa(in=j firstobs=2) end=done;
put 'D02P S ' _n_ x j done;
run;
data _null_;
put 'D02P P ' _n_;
merge work.d02pe work.d02pe end=done;
put 'D02P BAD';
run;
