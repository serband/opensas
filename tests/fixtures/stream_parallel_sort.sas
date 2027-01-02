%put C12 VERSION &sysvlong4;
data work.c12src;
length g $2;
input id k g $;
datalines;
1 2 B
2 . A
3 2 A
4 ._ B
5 2 B
6 .A A
7 . A
8 ._ B
9 2 .
10 .A A
11 2 A
12 2 .
13 -1 Z
14 -1 Z
15 2 B
16 . B
17 ._ B
;
run;
proc sort data=work.c12src out=work.c12s equals nothreads;
by k descending g;
run;
proc sort data=work.c12src out=work.c12t equals threads;
by k descending g;
run;
proc sort data=work.c12src out=work.c12u equals threads nodupkey;
by k descending g;
run;
data _null_; set work.c12s; put 'C12 S ' id; run;
data _null_; set work.c12t; put 'C12 T ' id; run;
data _null_; set work.c12u; put 'C12 U ' id; run;
data work.c12big;
length g $2;
do id=1 to 2049;
  k=mod(id,7);
  g=ifc(mod(id,2)=0,'B','A');
  output;
end;
run;
proc sort data=work.c12big out=work.c12v equals threads nodupkey;
by k descending g;
run;
data _null_; set work.c12v; put 'C12 V ' id; run;
