/* SAS 9.4 reference for scripts/check_replacement.py.
   Run in a fresh session. Six locked writes and the locked grouped query
   intentionally report errors. Both librefs point inside temporary WORK. */
%macro oscheck06;
  %local dir a b c rc opt;
  %let opt=%sysfunc(getoption(syntaxcheck));
  %let dir=%sysfunc(dcreate(os6check2071,%sysfunc(pathname(work))));
  %if %length(&dir)=0 %then %return;
  libname os6c "&dir";
  libname os6z "&dir";
  options nosyntaxcheck;
  %put C06 VERSION &sysvlong4;

  data os6c.src;
    length tag $4; label tag='New label'; format id best8.;
    tag='ab'; id=7; output; tag='xy'; id=3; output;
  run;
  data os6c.dest; label id='Original'; id=77; output; id=42; output; run;
  %let a=%sysfunc(open(os6c.dest,i));
  %let b=%sysfunc(open(os6z.dest,i));
  %let rc=%sysfunc(fetch(&a));
  %put C06 START &a &b %sysfunc(getvarn(&a,1));

  data os6c.dest; set os6c.src; run;
  %put C06 DATA &syserr;
  proc sort data=os6c.src out=os6c.dest; by id; run;
  %put C06 SORT &syserr;
  proc summary data=os6c.src nway; class tag; var id; output out=os6c.dest sum=tot; run;
  %put C06 SUMMARY &syserr;
  proc means data=os6c.src nway noprint; class tag; var id; output out=os6c.dest sum=tot; run;
  %put C06 MEANS &syserr;
  proc sql; create table os6c.dest as select id+1 as n from os6c.src; quit;
  %put C06 SQL &sqlrc &sqlobs;
  %let rc=%sysfunc(fetch(&a));
  %let rc=%sysfunc(fetch(&b));
  %put C06 HELD %sysfunc(getvarn(&a,1)) %sysfunc(getvarn(&b,1)) %sysfunc(varlabel(&b,1));

  %let rc=%sysfunc(close(&a));
  data os6c.dest; set os6c.src; run;
  %put C06 ONE &syserr;
  proc sql; create table os6c.dest as select tag,count(*) as n from os6c.src group by tag; quit;
  %put C06 SQLHELD &sqlrc &sqlobs &syserr;
  %let rc=%sysfunc(close(&b));
  data os6c.dest; set os6c.src; run;
  %put C06 NONE &syserr &syslast &sysnobs;
  %let c=%sysfunc(open(os6c.dest,i));
  %put C06 FRESH %sysfunc(attrn(&c,nobs)) %sysfunc(varname(&c,1)) %sysfunc(varlen(&c,1)) %sysfunc(varlabel(&c,1)) %sysfunc(varfmt(&c,2));
  %let rc=%sysfunc(close(&c));

  proc sql; create table os6c.dest as select tag,count(*) as n from os6c.src group by tag; quit;
  %put C06 SQLFREE &sqlrc &sqlobs &syserr &syslast;
  proc sort data=os6c.src out=os6c.dest; by id; run;
  %put C06 SORTFREE &syserr &sysnobs;
  proc summary data=os6c.src nway; class tag; var id; output out=os6c.dest sum=tot; run;
  %put C06 SUMMARYFREE &syserr &sysnobs;
  proc means data=os6c.src nway noprint; class tag; var id; output out=os6c.dest sum=tot; run;
  %put C06 MEANSFREE &syserr &sysnobs;
  data _null_; set os6z.dest; put 'C06 ROW ' tag= tot=; run;
  libname os6z clear;
  libname os6c clear;
  options &opt;
%mend;
%oscheck06;
