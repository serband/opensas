data work.os11src;
 do id=1 to 9; g=mod(id,2); output; end;
run;
options firstobs=2 obs=4;
data work.os11set; set work.os11src; where g=1; run;
data work.os11if; set work.os11src; if g=1; run;
data work.os11loc; set work.os11src(firstobs=1 obs=3); where g=1; run;
proc sort data=work.os11src out=work.os11ord; by descending id; run;
proc sort data=work.os11src out=work.os11flt; where g=1; by descending id; run;
proc summary data=work.os11src nway; class g; var id; output out=work.os11sum sum=total; run;
proc sql;
 create table work.os11all as select id from work.os11src;
 create table work.os11sql as select id from work.os11src where g=1;
 create table work.os11opt as select id from work.os11src(firstobs=1 obs=3) where g=1;
quit;
options firstobs=1 obs=max;
%macro rows(s);
 data _null_; set work.os11&s; put "C11 &s " id=; run;
%mend;
%rows(set)
%rows(if)
%rows(loc)
%rows(ord)
%rows(flt)
%rows(all)
%rows(sql)
%rows(opt)
data _null_; set work.os11sum; put 'C11 SUM ' g= total=; run;
options firstobs=2 obs=4;
proc sql;
create table work.os11a as select id from work.os11src where mod(id,2)=1 order by id desc;
create table work.os11b as select id from work.os11src(obs=3) where g=1;
create table work.os11c as select id from work.os11src(firstobs=3) where g=1;
create table work.os11d as select id from work.os11src(where=(id>2)) where g=1;
create table work.os11e as select g,sum(id) as id from work.os11src group by g;
quit;
options obs=max firstobs=1;
%rows(a)
%rows(b)
%rows(c)
%rows(d)
%rows(e)
options obs=0;
data work.os11z;set work.os11src;run;
proc sort data=work.os11src out=work.os11zs; by id;run;
proc sql;create table work.os11zq as select id from work.os11src;quit;
options obs=max;
%put C11 ZERO %sysfunc(exist(work.os11z)) %sysfunc(exist(work.os11zs)) %sysfunc(exist(work.os11zq));
%rows(z)
%rows(zs)
%rows(zq)
ods exclude all;
proc sql; select sum(id) as hidden from work.os11src; quit;
ods exclude none;
proc sql; select sum(id) as visible from work.os11src; quit;
