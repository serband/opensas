%put D03 VERSION &sysvlong4;
data work.d03m;
length k $2 tag $4;
input g k $ x tag $ keepme;
datalines;
. Z 10 base 1
1 B 11 old 1
1 A 12 one 0
2 C 21 keep 1
2 A 22 same 1
4 K 41 tail 1
;
run;
data work.d03t;
length k $2 tag $4;
input g k $ x tag $ y keepme;
datalines;
. Z . . 9 1
.A Y 7 add 1 0
1 B 91 edit 5 1
1 B . . 6 1
1 A .A . 7 1
2 C ._ new 8 1
3 D 31 ins 3 1
3 D . end . 1
5 H 51 last 5 1
;
run;
data work.d03e;
length k $2;
g=1;stop;
run;
data work.d03dup;
input id x;
datalines;
1 10
2 20
2 21
2 22
3 30
;
run;
data work.d03change;
input id x y;
datalines;
2 7 1
2 . 2
4 9 4
4 . 5
;
run;
data work.d03single;
input id x;
datalines;
1 11
3 33
;
run;
data work.d03extra;
input id x;
datalines;
1 ._
2 ._
3 .Z
4 .
;
run;
data work.d03a;
input id v $ x;
datalines;
._ red 11
. blue 22
1 one 33
2 two 44
;
run;
data work.d03b;
input id v $ x;
datalines;
._ _ ._
. . .
1 . 1
1 b 2
1 . 3
2 _ .Z
3 _ ._
;
run;
data work.d03char;
length v $8;
id=1;v='_';output;
id=2;v='__';output;
id=3;v='_abc';output;
id=4;v=' _';output;
id=5;v='_ ';output;
run;
data work.d03out;
update work.d03m(in=a) work.d03t(in=b) end=done;
by g descending k;
put 'D03 M ' _n_ g k x tag y a b first.g last.g first.k last.k done _error_;
run;
data _null_;
update work.d03m(in=a) work.d03t(in=b) updatemode=nomissingcheck end=done;
by g descending k;
put 'D03 N ' _n_ g k x tag y a b done;
run;
data _null_;
update work.d03m(in=a firstobs=2 obs=4) work.d03t(in=b firstobs=2 obs=6) end=done updatemode=missingcheck;
by g descending k;
where keepme=1;
put 'D03 W ' _n_ g k x tag y a b first.g last.g done;
run;
data _null_;
update work.d03m(in=s) work.d03t(in=s) end=done;
by g descending k;
put 'D03 S ' _n_ g k s done;
run;
data _null_;
put 'D03 E ' _n_;
update work.d03e work.d03e end=done;
by g descending k;
put 'D03 BAD';
run;
data work.d03dout;
update work.d03dup(in=a) work.d03change(in=b) end=done;
by id;
put 'D03 D ' _n_ id x y a b first.id last.id done _error_;
x=x+100;
if first.id then do; a=0; b=0; end;
run;
data _null_;set work.d03dout;put 'D03 O ' id x y;run;
data work.d03exp;
update work.d03e(in=a) work.d03t(in=b) end=done;
by g descending k;
if first.k then x=55;
output;
run;
data _null_;set work.d03exp;put 'D03 X ' g k x tag y;run;
data _null_;set work.d03out;put 'D03 R ' g k x tag y;run;
data _null_;
update work.d03dup(in=a) work.d03change(in=b) end=done;
by id;
put 'D03 F ' _n_ id x y a b first.id last.id done _error_;
run;
data _null_;
update work.d03single work.d03extra;
by id;
put 'D03 T ' id x;
run;
data work.d03z;
length v $8;
put 'D03 P ' _n_ id v x;
update work.d03a(in=a) work.d03b(in=b) end=done;
by id;
put 'D03 K ' _n_ id v x first.id last.id a b done;
if id=1 and x=3 then delete;
run;
data _null_; set work.d03z;put 'D03 Z ' id v x;run;
data _null_;
update work.d03a(in=a) work.d03b(in=b obs=0) end=done;
by id;
put 'D03 A ' id v x a b done;
run;
data _null_;
update work.d03a(firstobs=3) work.d03char;
by id;
put 'D03 C ' id v x;
run;
data _null_;
update work.d03a(firstobs=3) work.d03char updatemode=nomissingcheck;
by id;
put 'D03 U ' id v x;
run;
