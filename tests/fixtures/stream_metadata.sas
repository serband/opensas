%put C10 VERSION &sysvlong4;
data work.os10src(label='Portfolio');
 length grp $12 id 4 amt 8;
 label grp='Café name' id='Key' amt='Amount';
 format grp $char12. id z4. amt dollar10.2;
 informat grp $char12. id 4. amt comma8.;
 grp='B'; id=2; amt=23; output;
 grp='A'; id=3; amt=6; output;
 grp='A'; id=3; amt=5; output;
 grp='A'; id=.; amt=7; output;
run;
proc sort data=work.os10src out=work.os10sort; by grp descending id; run;
data work.os10set;set work.os10sort;run;
proc sort data=work.os10src out=work.os10drop(drop=id);by grp descending id;run;
proc sql;
 create table work.os10sql as select amt,id as num,grp as code from work.os10sort;
 create table work.os10part as select grp,amt from work.os10sort;
quit;
%macro view(member);
data _null_;
 length f i l enc sort $80;
 d=open("&member","IS"); l=attrc(d,'LABEL'); enc=attrc(d,'ENCODING'); sort=attrc(d,'SORTEDBY');
 put "C10 MEM &member " l= enc= sort=;
 if d then do j=1 to attrn(d,'NVARS');
 f=varfmt(d,j); i=varinfmt(d,j); w=varlen(d,j); l=varlabel(d,j);
 put 'C10 VAR ' j= f= i= w= l=;
 end; rc=close(d);
run;
proc contents data=&member out=work.os10meta noprint;run;
data _null_;set work.os10meta;put 'C10 KEY ' name= sorted= sortedby=;run;
%mend;
%view(work.os10sort)
%view(work.os10set)
%view(work.os10drop)
%view(work.os10sql)
%view(work.os10part)
data _null_; set work.os10sort; format grp id amt; put "C10 ROW " grp= id= amt=; run;
