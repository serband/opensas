/* GH#123 PR2: the opted-in external sort must preserve the complete PROC SORT
   surface: dataset options, labels/formats, NODUPKEY/DUPOUT=, SORTSEQ, and
   in-place output metadata. */
options memsize=64k;
data a; set sashelp.class; label name='Student name'; format height 8.2; run;
proc sort data=a(where=(age>11) keep=name sex age height) out=a;
  by sex descending height;
run;
proc print data=a(obs=10) noobs label; run;
proc sort data=a out=b nodupkey dupout=dups; by sex; run;
proc print data=b noobs label; run;
proc print data=dups(obs=5) noobs; run;
proc sort data=a out=l sortseq=linguistic; by name; run;
proc print data=l(obs=10) noobs; run;
