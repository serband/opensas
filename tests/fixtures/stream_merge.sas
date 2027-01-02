%put D02 VERSION &sysvlong4;
data work.d02l;
length k $2 tag $3;
input g k $ x tag $;
datalines;
. Z 1 lm
1 B 11 l1
1 B 12 l2
1 A 13 l3
2 C 21 l4
2 C 22 l5
2 C 23 l6
4 K 41 l7
;
run;
data work.d02r;
length k $2 tag $5;
input g k $ y tag $;
datalines;
. Z 2 rm
.A Z 3 ra
1 B 101 red01
1 B 102 blue
1 B 103 .
2 C 201 gold
3 A 301 solo
3 A 302 solo2
;
run;
data work.d02e;
length k $2;
g=0; z=0; stop;
run;
data work.d02out;
merge work.d02l(in=a) work.d02r(in=b) work.d02e(in=c) end=done;
by g descending k;
put 'D02 M ' _n_ g k x y tag a b c first.g last.g first.k last.k done;
run;
data _null_;
merge work.d02l(in=a) work.d02r(in=b) end=done;
by g descending k;
put 'D02 H ' _n_ g k x y tag a b done;
x=99; y=88; tag='chg';
run;
data _null_;
merge work.d02l(in=a firstobs=2 obs=5) work.d02r(in=b obs=4) end=done;
by g descending k;
where g>=1;
put 'D02 W ' _n_ g k x y tag a b first.g last.g first.k last.k done;
run;
data _null_;
merge work.d02l(in=j) work.d02r(in=j) end=done;
by g descending k;
put 'D02 S ' _n_ g k j done;
run;
data _null_;
merge work.d02l(in=a) work.d02r(in=b) end=done;
by g descending k;
where g=1 or g=2;
put 'D02 F ' _n_ g k x y a b first.k last.k done;
a=0; b=0;
run;
data _null_;
put 'D02 E ' _n_;
merge work.d02e(in=c) work.d02e(in=d) end=done;
by g descending k;
put 'D02 BAD';
run;
data _null_;
merge work.d02l(in=a obs=3) work.d02l(in=b firstobs=4) end=done;
by g descending k;
put 'D02 R ' _n_ g k x a b done;
run;
