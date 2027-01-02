/* SAS Studio 9.4 reference. Submit each section separately in the same
   session. Only interrupt the first submission during SLEEP. All names
   are disposable WORK members. The CLI check omits the timed section. */
%put C07 VERSION &sysvlong4;
data work.os07old; label id='Original'; id=77; output; id=42; output; run;
data work.os07src; id=7; output; id=3; output; run;
data work.os07old; set work.os07src; put 'C07 UNEXPECTED'; run cancel;
%put C07 DATA &syserr &syslast &sysnobs;
proc sort data=work.os07src out=work.os07old; by id; run cancel;
%put C07 SORT &syserr &syslast &sysnobs;
data _null_; set work.os07old; put 'C07 CHECK ' id=; run;
/* Interactive interrupt */
data work.os07old; id=99; output; do j=1 to 30; rc=sleep(1,1); end; run;
%put C07 END;

/* Second submission */
%put C07 LIVE &sysvlong4 %sysfunc(exist(work.os07old));
data _null_; set work.os07old; put 'C07 OLD ' id=; run;
data work.os07fresh; set work.os07src; run cancel;
%put C07 FRESH &syserr &syscc %sysfunc(exist(work.os07fresh));
proc summary data=work.os07src nway; class id; output out=work.os07sum; run cancel;
%put C07 SUMMARY &syserr &syscc &sysnobs %sysfunc(exist(work.os07sum));
proc sql; create table work.os07q as select id from work.os07src order by id; quit;
%put C07 SQL &sqlrc &sqlobs;
data _null_;set work.os07q;put 'C07 AGAIN ' id=;run;

/* Third submission */
proc sort data=work.os07src out=work.os07sort; by id; run cancel;
%put C07 SORTF &syserr &syscc &sysnobs %sysfunc(exist(work.os07sort));
proc means data=work.os07src nway noprint;class id;output out=work.os07old;run cancel;
%put C07 MEANS &syserr &syscc &sysnobs;
proc sql; create table work.os07sql as select id from work.os07src;run cancel;quit;
%put C07 SQLF &syserr &sqlrc &sqlobs %sysfunc(exist(work.os07sql));
data _null_;set work.os07old; put 'C07 KEEP ' id=;run;
